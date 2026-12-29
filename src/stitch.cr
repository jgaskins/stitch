require "db"

require "./types"
require "./query"
require "./config"
require "./query_builder"
require "./model"

module Stitch
  VERSION = "0.1.0"

  class Error < ::Exception
  end

  class UnexpectedEmptyResultSet < Error
  end

  def self.transaction(& : DB::Transaction -> T) forall T
    result = uninitialized T
    completed = false
    CONFIG.write_db.transaction do |txn|
      result = yield txn
      completed = true
    end

    if completed
      result
    else
      raise "Transaction block is incomplete - unexpected rollback?"
    end
  end

  # :nodoc:
  struct UpdateOperation(T)
    def initialize(@queryable : DB::Database | DB::Connection)
    end

    def call(query, set values, where : QueryExpression? = nil, args : Array = [] of Value) : Array(T)
      sql, args = render(query, assignments(values, args), where, returning: true)
      @queryable.query_all sql, args: args, as: T
    end

    # Returns the number of rows updated instead of the rows themselves
    def call!(query, set values, where : QueryExpression? = nil, args : Array = [] of Value) : Int64
      sql, args = render(query, assignments(values, args), where, returning: false)
      @queryable.exec(sql, args: args).rows_affected
    end

    private def render(query, assignments : QueryExpression, where : QueryExpression?, *, returning : Bool) : {String, Array(Value)}
      args = [] of Value
      sql = String.build do |str|
        str << "UPDATE " << query.sql_table_reference << " SET "
        assignments.to_sql str, args

        if where
          str << " WHERE "
          where.to_sql str, args
        end

        if returning
          str << " RETURNING "
          query.returning_columns str
        end
      end
      {sql, args}
    end

    private def assignments(values : NamedTuple, args) : QueryExpression
      args = [] of Value
      sql = String.build do |str|
        values.each_with_index do |key, value, index|
          str << ", " unless index.zero?
          str << key << " = ?"
          args << value.as(Value)
        end
      end
      QueryExpression.new(sql, args)
    end

    private def assignments(values : String, args : Array) : QueryExpression
      QueryExpression.parse(values, args)
    end
  end

  # :nodoc:
  struct DeleteOperation
    def initialize(@queryable : DB::Database | DB::Connection)
    end

    def call(table_reference : String, where : QueryExpression)
      sql = String.build do |str|
        str << "DELETE FROM " << table_reference
        str << " WHERE "
        where.to_sql str
      end

      @queryable
        .exec(sql, args: where.values)
        .rows_affected
    end

    def call(table_reference : String, where : Nil)
      raise UnscopedDeleteOperation.new("Invoked a DeleteOperation with no WHERE clause. If this is intentional, use a TruncateOperation instead")
    end

    class UnscopedDeleteOperation < Exception
    end
  end

  class Exception < ::Exception
  end

  class NotFound < Exception
  end
end
