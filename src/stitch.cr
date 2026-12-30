require "db"

require "./ext/sqlite3"
require "./types"
require "./query"
require "./config"
require "./transaction"
require "./query_builder"
require "./model"

module Stitch
  VERSION = "0.1.0"

  class Error < ::Exception
  end

  class UnexpectedEmptyResultSet < Error
  end

  # Runs the block in a transaction on the write DB. It commits when the block
  # ends, or rolls back if the block raises. Yields a `Stitch::Transaction`,
  # which allows you to execute callbacks after the transaction is committed
  # or rolled back.
  def self.transaction(& : Transaction -> T) forall T
    result = uninitialized T
    completed = false
    transaction = nil

    begin
      CONFIG.write_db.using_connection do |connection|
        txn = transaction = Transaction.new(connection.begin_transaction, run_hooks: true)
        begin
          result = yield txn
          completed = true
        rescue DB::Rollback
          rollback txn
        rescue ex
          rollback txn
          raise ex
        ensure
          # In `ensure` so that it also commits if the block uses `return` or `break`
          commit txn
        end
      end
    rescue ex
      transaction.try &.run_hooks(error: ex)
      raise ex
    ensure
      # Does nothing if they already ran in the `rescue`
      transaction.try &.run_hooks
    end

    if completed
      result
    else
      raise "Transaction block is incomplete - unexpected rollback?"
    end
  end

  private def self.commit(txn : Transaction) : Nil
    txn.commit unless txn.closed?
  rescue ex
    # SQLite leaves the transaction open if it can't commit, for example because
    # of a deferred foreign key
    rollback txn
    raise ex
  end

  private def self.rollback(txn : Transaction) : Nil
    txn.rollback unless txn.closed?
  rescue ex
    # Some errors make SQLite roll back by itself, and then `ROLLBACK` fails
    CONFIG.log.debug(exception: ex) { "Could not roll back transaction" }
    txn.close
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
