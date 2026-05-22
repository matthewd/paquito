# frozen_string_literal: true

gem "activerecord", ">= 7.0"
require "paquito/errors"

module Paquito
  class ActiveRecordCoder
    EMPTY_HASH = {}.freeze
    LOAD_CACHE_KEY = :__paquito_active_record_coder_load_cache__
    private_constant :LOAD_CACHE_KEY

    class << self
      def dump(record)
        instances = InstanceTracker.new
        serialized_associations = serialize_associations(record, instances)
        serialized_records = instances.map { |r| serialize_record(r) }
        [serialized_associations, *serialized_records]
      end

      def with_load_cache
        previous_load_cache = current_load_cache
        Thread.current[LOAD_CACHE_KEY] = {}
        yield
      ensure
        Thread.current[LOAD_CACHE_KEY] = previous_load_cache
      end

      def current_load_cache
        Thread.current[LOAD_CACHE_KEY]
      end

      def load(payload, load_cache = current_load_cache)
        load_cache ||= {}
        instances = InstanceTracker.new
        serialized_associations, *serialized_records = payload
        serialized_records.each { |attrs| instances.push(deserialize_record(attrs, load_cache)) }
        deserialize_associations(serialized_associations, instances)
      end

      def columns_digest(klass)
        str = +""
        klass.columns_hash.each do |name, column|
          str << "," unless str.empty?
          str << name << ":" << column.sql_type
        end
        ::Digest::MD5.digest(str).unpack1("s")
      end

      private

      # Records without associations, or which have already been visited before,
      # are serialized by their id alone.
      #
      # Records with associations are serialized as a two-element array including
      # their id and the record's association cache.
      #
      def serialize_associations(record, instances)
        return unless record

        if (id = instances.lookup(record))
          payload = id
        else
          payload = instances.push(record)

          cached_associations = record.class.reflect_on_all_associations.select do |reflection|
            record.association_cached?(reflection.name)
          end

          unless cached_associations.empty?
            serialized_associations = cached_associations.map do |reflection|
              association = record.association(reflection.name)

              serialized_target = if reflection.collection?
                association.target.map { |target_record| serialize_associations(target_record, instances) }
              else
                serialize_associations(association.target, instances)
              end

              [reflection.name, serialized_target]
            end

            payload = [payload, serialized_associations]
          end
        end

        payload
      end

      def deserialize_associations(payload, instances)
        return unless payload

        id, associations = payload
        record = instances.fetch(id)

        associations&.each do |name, serialized_target|
          begin
            association = record.association(name)
          rescue ActiveRecord::AssociationNotFoundError
            raise AssociationMissingError, "undefined association: #{name}"
          end

          target = if association.reflection.collection?
            serialized_target.map! { |serialized_record| deserialize_associations(serialized_record, instances) }
          else
            deserialize_associations(serialized_target, instances)
          end

          association.target = target
        end

        record
      end

      def serialize_record(record)
        [
          record.class.name,
          attributes_for_database(record),
          record.new_record?,
          record.class.paquito_columns_digest,
        ]
      end

      def attributes_for_database(record)
        attributes = record.attributes_for_database
        attributes.transform_values! { |attr| attr.is_a?(::ActiveModel::Type::Binary::Data) ? attr.to_s : attr }
        attributes
      end

      def deserialize_record(serialized_record, load_cache)
        class_name = serialized_record[0]
        attributes_from_database = serialized_record[1]
        new_record = serialized_record.fetch(2, false)
        hash = serialized_record[3]

        klass, expected_digest, attributes_builder = load_cache[class_name] ||= begin
          klass = begin
            Object.const_get(class_name)
          rescue NameError
            raise ClassMissingError, "undefined class: #{class_name}"
          end

          [klass, klass.paquito_columns_digest, klass.attributes_builder]
        end

        if hash && hash != expected_digest
          raise ColumnsDigestMismatch,
            "\"#{hash}\" does not match the expected digest of \"#{expected_digest}\""
        end

        # Ideally we'd like to call `klass.instantiate`, however it doesn't allow to pass
        # wether the record was persisted or not.
        attributes = attributes_builder.build_from_database(attributes_from_database, EMPTY_HASH)
        klass.allocate.init_with_attributes(attributes, new_record)
      end
    end

    class Error < ::Paquito::Error
    end

    class ClassMissingError < Error
    end

    class AssociationMissingError < Error
    end

    class ColumnsDigestMismatch < Error
    end

    class InstanceTracker
      def initialize
        @instances = []
        @ids = {}.compare_by_identity
      end

      def map(&block)
        @instances.map(&block)
      end

      def fetch(*args, &block)
        @instances.fetch(*args, &block)
      end
      ruby2_keywords :fetch if respond_to?(:ruby2_keywords, true)

      def push(instance)
        id = @ids[instance] = @instances.size
        @instances << instance
        id
      end

      def lookup(instance)
        @ids[instance]
      end
    end
  end
end
