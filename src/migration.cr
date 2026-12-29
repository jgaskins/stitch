require "log"
require "benchmark"
require "sqlite3"
require "./config"

module Stitch
  class Migration
    QueryLog  = ::Log.for("sql")
    ENV_MATCH = /\$(\w+)/

    getter name : String
    getter added_at : Time?
    setter up : String
    setter down : String

    def initialize(@name, @added_at = nil, @up = "", @down = "")
    end

    # Creates a timestamped directory containing `up.sql` and `down.sql`,
    # returning its path.
    def self.generate(name : String, dir : String = "db/migrations") : String
      path = File.join(dir, "#{Time.utc.to_s("%Y_%m_%d_%H_%M_%S_%9N")}-#{name}")
      Dir.mkdir_p path
      File.write File.join(path, "up.sql"), <<-SQL
        CREATE TABLE foo(
          id INTEGER PRIMARY KEY AUTOINCREMENT,
          -- other attributes can go here
          created_at TEXT NOT NULL DEFAULT (datetime('now')),
          updated_at TEXT NOT NULL DEFAULT (datetime('now'))
        );

        SQL
      File.write File.join(path, "down.sql"), "DROP TABLE foo;\n"
      path
    end

    # Runs every statement in `sql` on a single connection, stopping at the
    # first one that fails.
    def execute(sql : String, db : DB::Database = CONFIG.write_db) : Nil
      QueryLog.info { sql }
      measurement = Benchmark.measure do
        db.using_connection do |connection|
          # `DB::Database#exec` only prepares the first statement and silently
          # discards the rest, so we have to use SQLite's own multi-statement API.
          sqlite = connection.as(SQLite3::Connection)
          unless LibSQLite3.exec(sqlite, sql, nil, nil, nil) == 0
            error = SQLite3::Exception.new(sqlite)
            # If the SQL opened a transaction, don't return the connection to the
            # pool with it still open. This is a no-op when there isn't one.
            LibSQLite3.exec(sqlite, "ROLLBACK", nil, nil, nil)
            raise error
          end
        end
      end
      QueryLog.info { "-- #{measurement.real.humanize}s" }
    end

    def up(env = ENV, db : DB::Database = CONFIG.write_db)
      execute up_sql(env), db
    end

    def down(env = ENV, db : DB::Database = CONFIG.write_db)
      execute down_sql(env), db
    end

    def up_sql(env)
      @up.gsub(ENV_MATCH) { |match| env.fetch($1, match) }
    end

    def down_sql(env)
      @down.gsub(ENV_MATCH) { |match| env.fetch($1, match) }
    end
  end
end
