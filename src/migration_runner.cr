require "log"
require "sqlite3"
require "./stitch"
require "./migration"

module Stitch
  # Runs and rolls back the migrations in a directory, recording which ones have
  # been run in the `schema_migrations` table.
  #
  # Migrations are identified by their directory name. Methods that accept a
  # `name` take either that or the part following the timestamp, so
  # `2026_01_02_03_04_05_000000000-CreateUsers` can be called `CreateUsers`.
  class MigrationRunner
    MigrationLog = ::Log.for("migrations")

    class Error < Stitch::Error
    end

    def initialize(@db : DB::Database = CONFIG.write_db, @dir : String = "db/migrations")
      @db.exec "CREATE TABLE IF NOT EXISTS schema_migrations (name TEXT PRIMARY KEY)"
    end

    # Run all pending migrations, oldest first.
    def run : Nil
      pending = available - completed
      if pending.empty?
        MigrationLog.info { "Migrations up to date." }
      end
      pending.each { |id| migrate id }
    end

    # Run only the specified migration.
    def run(name : String) : Nil
      id = find(name, in: available)
      if completed.includes? id
        MigrationLog.info { "#{id} has already been run." }
      else
        migrate id
      end
    end

    # Roll back the specified migration, or the most recent one.
    def rollback(name : String? = nil) : Nil
      revert find_completed(name)
    end

    # Roll back the specified migration, or the most recent one, and run it again.
    def redo(name : String? = nil) : Nil
      id = find_completed(name)
      revert id
      migrate id
    end

    # All migrations that have been run, oldest first.
    def completed : Array(String)
      @db.query_all "SELECT name FROM schema_migrations ORDER BY name", as: String
    end

    # All migrations in the migrations directory, oldest first.
    def available : Array(String)
      return [] of String unless Dir.exists? @dir

      # Directory listings come back in an arbitrary order
      Dir.children(@dir)
        .select { |entry| File.directory? File.join(@dir, entry) }
        .sort!
    end

    private def migrate(id : String) : Nil
      migration = Migration.new(id, up: read(id, "up.sql"))
      MigrationLog.info { "-- Running #{id}" }
      migration.up db: @db
      @db.exec "INSERT INTO schema_migrations (name) VALUES (?)", id
    end

    private def revert(id : String) : Nil
      migration = Migration.new(id, down: read(id, "down.sql"))
      MigrationLog.info { "-- Rolling back #{id}" }
      migration.down db: @db
      @db.exec "DELETE FROM schema_migrations WHERE name = ?", id
    end

    private def read(id : String, filename : String) : String
      path = File.join(@dir, id, filename)
      raise Error.new("Missing migration file: #{path}") unless File.file? path
      File.read path
    end

    private def find_completed(name : String) : String
      find(name, in: completed)
    rescue ex : Error
      # Distinguish a typo from a migration that hasn't been run
      id = find(name, in: available)
      raise ex if completed.includes? id
      raise Error.new("#{id} has not been run")
    end

    private def find_completed(name : Nil) : String
      completed.last? || raise Error.new("No migration to roll back")
    end

    private def find(name : String, in ids : Array(String)) : String
      return name if ids.includes? name

      matches = ids.select { |id| id.sub(/\A[\d_-]+[-_]/, "") == name }
      case matches.size
      when 0
        raise Error.new("No migration named #{name.inspect}")
      when 1
        matches.first
      else
        raise Error.new("Multiple migrations are named #{name.inspect}. Use the full name: #{matches.join(", ")}")
      end
    end
  end
end
