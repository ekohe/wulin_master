# frozen_string_literal: true

require "wulin_master/components/grid/column/sql_adapter"

module WulinMaster
  module ColumnFilter
    NUMERIC_TYPES = %i[integer float decimal].freeze
    # A whole filter value such as "<200" or ">= 12.5"
    NUMERIC_COMPARISON = /\A\s*(<=|>=|<|>|=)\s*([-+]?(?:\d+(?:\.\d*)?|\.\d+))\s*\z/
    TEMPORAL_TYPES = %i[date datetime].freeze
    DATE_COMPARISON = /\A\s*(<=|>=|<|>)\s*(\d{4}-\d{2}-\d{2}|\d{1,2}\/\d{1,2}\/(?:\d{4}|\d{2}))(?:[ T]((?:[01]\d|2[0-3]):[0-5]\d(?::[0-5]\d)?))?\s*\z/
    TEXT_DATE_TIME = "([ T](?:[01][0-9]|2[0-3]):[0-5][0-9](?::[0-5][0-9])?)?$"

    # Apply a where condition on the query to filter the result set with the filtering value
    def apply_filter(query, filtering_value, filtering_operator = "equals")
      adapter = WulinMaster::SqlAdapter.new(model, query)
      filtering_operator ||= "equals"
      return query if filtering_value.blank?

      # Search by NULL
      return filter_by_null(query, filtering_value, filtering_operator, adapter) if filtering_value.to_s.casecmp("null").zero?

      if filtering_operator == "equals" && filtering_value.to_s.lstrip.start_with?("<", ">") && model < ActiveRecord::Base
        comparison_query = apply_date_comparisons(query, filtering_value)
        return comparison_query if comparison_query
      end

      # Although RoleUser `belongs_to` user, User (in WulinOAuth) doesn't provide
      # `has_many` relationship to RoleUser since it is not inherited from
      # ActiveRecord. For this reason, query for RoleUser should use filter_without_reflection.
      unless reflection && (defined?(RolesUser) ? query != RolesUser : true)
        return filter_without_reflection(query, filtering_value, filtering_operator, sql_type, adapter)
      end
      filter_with_reflection(query, filtering_value, filtering_operator, adapter)
    end

    private

    def apply_date_comparisons(query, value)
      return if reflection && !(reflection.klass < ActiveRecord::Base)

      type = reflection ? column_type(reflection.klass, source) : sql_type
      expression = @options[:sql_expression]
      native = TEMPORAL_TYPES.include?(type)
      text = %i[string text].include?(type) || (type == :unknown && expression)
      return unless native || text

      clauses = value.to_s.split("&", -1).map { |part| date_comparison(part, type) }
      return (query.none if native) if clauses.any?(&:nil?)

      field = expression || (reflection ? "#{relation_table_name}.#{source}" : "#{model.table_name}.#{source}")
      clauses.reduce(query) do |relation, (operator, bound)|
        case type
        when :date
          relation.where("(#{field}) #{operator} ?::timestamp", bound)
        when :datetime
          relation.where("((#{field})::timestamptz AT TIME ZONE ?) #{operator} ?::timestamp", time_zone_offset, bound)
        else
          compare_formatted_date(relation, field, operator, bound)
        end
      end
    end

    def date_comparison(part, type)
      match = DATE_COMPARISON.match(part)
      return unless match

      operator, date, time = match.captures
      format = "%Y-%m-%d"
      if date.include?("/")
        date = date.sub(/\/(\d{2})\z/, '/20\1')
        format = (type == :date && WulinMaster.config.date_format == "us") ? "%m/%d/%Y" : "%d/%m/%Y"
      end
      clock = time || "00:00:00"
      clock += ":00" if clock.length == 5
      start = DateTime.strptime("#{date} #{clock}", "#{format} %H:%M:%S")
      return if start.year < 1

      if %w[<= >].include?(operator)
        # Include or exclude the entire day, minute or second shown in the filter.
        start += case time&.length
        when 5 then Rational(1, 1440)
        when 8 then Rational(1, 86_400)
        else 1
        end
        operator = (operator == "<=") ? "<" : ">="
      end
      [operator, start.strftime("%Y-%m-%d %H:%M:%S")]
    rescue ArgumentError
      nil
    end

    def compare_formatted_date(query, field, operator, bound)
      # Normalize values produced by report views. Unrecognized text becomes NULL
      # so blanks and other labels never cause PostgreSQL casting errors.
      value = "btrim((#{field})::text)"
      iso = "^[0-9]{4}-(?:0[1-9]|1[0-2])-(?:0[1-9]|[12][0-9]|3[01])" + TEXT_DATE_TIME
      slash = "^(0[1-9]|[12][0-9]|3[01])/(0[1-9]|1[0-2])/"
      four_digit = slash + "([0-9]{4})" + TEXT_DATE_TIME
      two_digit = slash + "([0-9]{2})" + TEXT_DATE_TIME
      query.where(<<~SQL.squish, iso, four_digit, four_digit, '\3-\2-\1\4', two_digit, two_digit, '20\3-\2-\1\4', bound)
        overlay('0000-00-00 00:00:00' placing replace(
          CASE WHEN #{value} ~ ? THEN #{value}
               WHEN #{value} ~ ? THEN regexp_replace(#{value}, ?, ?)
               WHEN #{value} ~ ? THEN regexp_replace(#{value}, ?, ?)
          END, 'T', ' ') from 1) COLLATE "C" #{operator} ?
      SQL
    end

    def filter_by_null(query, _filtering_value, filtering_operator, adapter)
      operator = case filtering_operator
      when "equals" then ""
      when "not_equals" then "NOT"
      end

      adapter.null_query(complete_column_name, operator, self)
      return adapter.query unless reflection

      if @options[:sql_expression]
        query.where("#{@options[:sql_expression]} IS #{operator} NULL")
      else
        query.where("#{relation_table_name}.#{source} IS #{operator} NULL")
      end
    end

    def filter_with_reflection(query, filtering_value, filtering_operator, adapter)
      if @options[:sql_expression]
        operator = if @options[:exact_filter]
          "exact"
        else
          %w[equals =].include?(filtering_operator) ? "ILIKE" : "NOT ILIKE"
        end
        WulinMaster::SqlQuery.string_query(query, @options[:sql_expression], filtering_value, self, operator)
      else
        if %w[include exclude].include?(filtering_operator)
          return apply_foreign_key_filter(query, filtering_operator, filtering_value) if reflection.macro == :belongs_to

          return apply_inclusion_filter(query, filtering_operator, filtering_value)
        end

        column_type = column_type(reflection.klass, source)
        if NUMERIC_TYPES.include?(column_type) && (comparison = filtering_value.to_s.match(NUMERIC_COMPARISON))
          return query.where("#{relation_table_name}.#{source} #{comparison[1]} ?", numeric_filter_value(comparison[2]))
        end
        # for string column
        normal_type = %i[integer float decimal boolean date datetime].include?(column_type)
        return apply_association_subquery_filter(query, filtering_value, filtering_operator) if association_subquery_filter?(column_type)
        return apply_string_filter(query, filtering_operator, filtering_value) unless source =~ /(_)?id$/ || normal_type
        # for special column,
        filtering_value = format_filtering_value(filtering_value, column_type)
        apply_equation_filter(query, filtering_operator, filtering_value, column_type.to_s, adapter) if %w[equals not_equals].include? filtering_operator
      end
    end

    # Bound as a number, not a quoted string: PostgreSQL rejects `integer_column < '2.5'`.
    # Whole numbers stay Integer so `integer_column = 5` can still use its index.
    def numeric_filter_value(text)
      text.match?(/\A[-+]?\d+\z/) ? text.to_i : text.to_d
    end

    def association_subquery_filter?(column_type)
      return false unless reflection
      return false if @options[:sql_expression]
      return false if reflection.respond_to?(:polymorphic?) && reflection.polymorphic?
      return false unless reflection.klass < ActiveRecord::Base
      return false unless %i[has_many has_and_belongs_to_many].include?(reflection.macro)
      return false if source =~ /(_)?id$/

      !%i[integer float decimal boolean date datetime].include?(column_type)
    end

    def apply_association_subquery_filter(query, filtering_value, filtering_operator)
      operator, value = association_filter_operator_and_value(filtering_operator, filtering_value)
      matching_ids = WulinMaster::SqlQuery.string_query(
        association_subquery_relation(query),
        "#{relation_table_name}.#{source}",
        value,
        self,
        operator
      ).distinct.select(model.arel_table[:id])

      query.where(model.table_name => {id: matching_ids})
    end

    def association_subquery_relation(query)
      query.all.except(:select, :order).joins(association_filter_name)
    end

    def association_filter_name
      (@options[:through] || name).to_sym
    end

    def association_filter_operator_and_value(filtering_operator, filtering_value)
      if @options[:exact_filter]
        filtering_value = "!#{filtering_value}" if filtering_operator == 'not_equals'
        ['exact', filtering_value]
      else
        [filtering_operator == 'not_equals' ? 'NOT ILIKE' : 'ILIKE', filtering_value]
      end
    end

    def apply_equation_filter(query, operator, value, column_type, adapter)
      if %w[date datetime].include? column_type
        filter_by_datetime(query, operator, "#{relation_table_name}.#{source}", value)
      elsif column_type == "boolean"
        adapter.boolean_query("#{relation_table_name}.#{source}", value, self)
        adapter.query
      else
        where_condition = {relation_table_name.to_sym => {source.to_sym => value}}
        return query.where.not(where_condition) unless operator == "equals"
        query.where(where_condition)
      end
    end

    def filter_by_datetime(query, operator, field, value)
      sql_operator = %w[equals =].include?(operator) ? "LIKE" : "NOT LIKE"

      # Determine if this is a Date field (without time component)
      is_date_only = field =~ /#{model.table_name}\.(\w+)$/ &&
        model.columns_hash[$1]&.type == :date

      # Handle comma-separated values (e.g., "11,12,13" to match 11/*, 12/*, 13/*)
      if value.include?(",")
        values = value.split(",").map(&:strip).reject(&:empty?)

        # If no valid values after splitting, return query unchanged
        return query if values.empty?

        if is_date_only
          # For Date fields (without time), don't apply timezone conversion
          conditions = values.map { "to_char(#{field}::date, 'DD/MM/YYYY') #{sql_operator} UPPER(?)" }
          params = values.map { |v| "#{v}%" }
        else
          # For DateTime/timestamp fields, apply timezone conversion
          conditions = values.map { "to_char(#{field}::timestamptz AT TIME ZONE ?, '#{datetime_to_char_format}') #{sql_operator} UPPER(?)" }
          params = values.flat_map { |v| [time_zone_offset, "#{v}%"] }
        end

        # Use OR for LIKE (equals), AND for NOT LIKE (not_equals)
        joiner = (sql_operator == "LIKE") ? " OR " : " AND "
        query.where([conditions.join(joiner), *params])
      elsif is_date_only
        query.where(["to_char(#{field}::date, 'DD/MM/YYYY') #{sql_operator} UPPER(?)", "#{value}%"])
      # For Date fields (without time), don't apply timezone conversion
      else
        # For DateTime/timestamp fields, apply timezone conversion
        query.where([
          "to_char(#{field}::timestamptz AT TIME ZONE ?, '#{datetime_to_char_format}') #{sql_operator} UPPER(?)",
          time_zone_offset,
          "#{value}%"
        ])
      end
    end

    def datetime_to_char_format
      (datetime_format == :with_seconds) ? "DD/MM/YYYY HH24:MI:SS" : "DD/MM/YYYY HH24:MI"
    end

    def time_zone_offset
      @options[:time_zone].presence || Time.zone.tzinfo.name
    end

    def apply_foreign_key_filter(query, operator, value)
      fk = "#{model.table_name}.#{reflection.foreign_key}"
      if operator == "include"
        query.where("#{fk} = ?", value)
      else
        query.where("#{fk} != ? OR #{fk} IS NULL", value)
      end
    end

    def apply_inclusion_filter(query, operator, value)
      relation_class = reflection.klass
      ids = relation_class.where("#{relation_table_name}.#{source} = ?", value).map do |e|
        real_relation_name = relation_class.reflections.find { |k| k[1].klass.name == model.name }
        raise "Couldn't find relation to model #{model.name} in model #{relation_class}" if real_relation_name.nil?

        real_relation_name = real_relation_name[0]
        records = e.send(real_relation_name)
        records = [records].compact unless records.respond_to?(:map)
        records.map(&:id)
      end.flatten.uniq
      if ids.blank?
        operator = (operator == "include") ? "IS" : "IS NOT"
        query.where("#{model.table_name}.id #{operator} NULL")
      else
        operator = (operator == "include") ? "IN" : "NOT IN"
        query.where("#{model.table_name}.id #{operator} (?)", ids)
      end
    end

    def apply_string_filter(query, operator, value)
      if @options[:exact_filter]
        # For exact filter with not_equals, prefix the value with !
        if operator == "not_equals"
          value = "!#{value}"
        end
        operator = "exact"
      else
        operator = case operator
        when "equals" then "ILIKE"
        when "not_equals" then "NOT ILIKE"
        end
      end
      WulinMaster::SqlQuery.string_query(query, "#{relation_table_name}.#{source}", value, self, operator)
    end

    def format_filtering_value(value, column_type)
      formatted_value = case column_type
      when :integer
        value.to_i
      when :float, :decimal
        value.to_f
      when :boolean
        true_values = %w[y yes ye t true]
        true_values.include?(value.downcase)
      else
        value
      end
    end

    def filter_without_reflection(query, filtering_value, filtering_operator, column_sql_type, adapter)
      field = "#{model.table_name}.#{source}"
      match_data = filtering_value.match(/\s*(>=?|<=?|=)*\s*(.*)/)
      operator = match_data[1] || filtering_operator

      operator = "=" if operator == "equals"
      operator = "NOT ILIKE" if operator == "not_equals"

      text = match_data[2].strip

      case column_sql_type.to_s
      when "date", "datetime"
        filter_by_datetime(query, operator, field, text)
      when "boolean"
        true_values = %w[y yes ye t true]
        true_or_false = true_values.include?(filtering_value.downcase)
        adapter.boolean_query(complete_column_name, true_or_false, self, operator)
        adapter.query
      when "enum"
        filtering_value = model.send(source.to_s.pluralize).find do |key, value|
          value if key.downcase.start_with?(filtering_value.downcase)
        end
        query.where(source => filtering_value)
      else
        # number
        if %w[integer float decimal].include?(sql_type.to_s) &&
            (table_column? || @options[:sql_expression]) &&
            operator &&
            text.match(/\A[-+]?[0-9]*\.?[0-9]+\Z/)
          operator = "<>" if operator == "NOT ILIKE"
          query.where(["#{@options[:sql_expression] || field} #{operator} ?", numeric_filter_value(text)])
        # string etc.
        else
          # Use IN/NOT IN for numeric columns: matches number(,number)*
          if %w[integer float decimal].include?(sql_type.to_s) &&
              table_column? &&
              filtering_value.match?(/\A[-+]?\d*\.?\d+(,[-+]?\d*\.?\d+)*\Z/)

            values = filtering_value.split(",")
            numeric_values = (sql_type.to_s == "integer") ? values.map(&:to_i) : values.map(&:to_f)

            if filtering_operator == "not_equals"
              return query.where.not(source => numeric_values)
            else
              return query.where(source => numeric_values)
            end
          end

          # Fall through to string_query for complex patterns (AND, null, etc.)
          if @options[:exact_filter] || %w[integer float decimal].include?(sql_type.to_s)
            # For exact filter with not_equals, we need to add ! prefix back
            if operator == "NOT ILIKE" || filtering_operator == "not_equals"
              filtering_value = "!#{filtering_value}"
            end
            args = [complete_column_name, filtering_value, self, "exact"]
          else
            args = [complete_column_name, filtering_value, self]
            args << operator if /^(exact|NOT\ ILIKE)$/.match?(operator)
          end
          adapter.string_query(*args)
          adapter.query
        end
      end
    end
  end
end
