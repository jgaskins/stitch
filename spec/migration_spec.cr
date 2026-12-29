require "./spec_helper"
require "file_utils"
require "../src/migration_runner"

Stitch::Migration::QueryLog.level = :none
Stitch::MigrationRunner::MigrationLog.level = :none

private A = "2026_01_01_00_00_00_000000000-A"
private B = "2026_01_02_00_00_00_000000000-B"
private C = "2026_01_03_00_00_00_000000000-C"

private def with_migrations(ids = [C, A, B], &)
  dir = File.tempname("stitch-migrations")
  Dir.mkdir_p dir
  ids.each do |id|
    table = id.split('-').last.downcase
    write_migration dir, id,
      up: "CREATE TABLE #{table}(id INTEGER); INSERT INTO log (entry) VALUES ('up #{table}');",
      down: "DROP TABLE #{table}; INSERT INTO log (entry) VALUES ('down #{table}');"
  end

  DB.open "sqlite3::memory:" do |db|
    db.exec "CREATE TABLE log (id INTEGER PRIMARY KEY, entry TEXT)"
    yield Stitch::MigrationRunner.new(db, dir), db, dir
  end
ensure
  FileUtils.rm_rf dir if dir
end

private def write_migration(dir, id, up, down)
  Dir.mkdir_p File.join(dir, id)
  File.write File.join(dir, id, "up.sql"), up
  File.write File.join(dir, id, "down.sql"), down
end

private def log(db)
  db.query_all "SELECT entry FROM log ORDER BY id", as: String
end

describe Stitch::Migration do
  it "interpolates ENV vars, ignoring missing ones" do
    migration = Stitch::Migration.new("Yep", up: "SELECT $UP, $NOPE", down: "SELECT $DOWN, $NOPE")
    env = {"UP" => "1", "DOWN" => "2"}

    migration.up_sql(env).should eq "SELECT 1, $NOPE"
    migration.down_sql(env).should eq "SELECT 2, $NOPE"
  end

  it "runs triggers and string literals containing semicolons" do
    DB.open "sqlite3::memory:" do |db|
      Stitch::Migration.new("Trigger", up: <<-SQL).up(db: db)
        CREATE TABLE t (name TEXT);
        CREATE TABLE audit (name TEXT);
        CREATE TRIGGER t_audit AFTER INSERT ON t BEGIN
          INSERT INTO audit VALUES (new.name);
          INSERT INTO audit VALUES ('; done');
        END;
        INSERT INTO t VALUES ('a;b');
        SQL

      db.query_all("SELECT name FROM audit", as: String).should eq ["a;b", "; done"]
    end
  end

  it "rolls back a transaction left open by a failed migration" do
    DB.open "sqlite3::memory:" do |db|
      migration = Stitch::Migration.new("Broken", up: "BEGIN; CREATE TABLE t (id INTEGER); SELECT * FROM nope; COMMIT;")

      expect_raises(SQLite3::Exception, "no such table: nope") { migration.up(db: db) }

      db.scalar("SELECT count(*) FROM sqlite_master WHERE name = 't'").should eq 0
      db.exec "BEGIN" # Raises if there is still a transaction open
      db.exec "ROLLBACK"
    end
  end

  it "generates a migration that can be run and rolled back" do
    with_migrations([] of String) do |runner, db, dir|
      path = Stitch::Migration.generate("CreateFoo", dir)

      File.basename(path).should match /\A\d{4}(_\d\d){5}_\d{9}-CreateFoo\z/
      runner.run "CreateFoo"
      db.scalar("SELECT count(*) FROM foo").should eq 0
      runner.rollback "CreateFoo"
      runner.completed.should be_empty
    end
  end
end

describe Stitch::MigrationRunner do
  it "runs pending migrations in order, including every statement" do
    with_migrations do |runner, db|
      runner.run
      runner.run

      log(db).should eq ["up a", "up b", "up c"]
      runner.completed.should eq [A, B, C]
    end
  end

  it "runs only the named migration, once" do
    with_migrations do |runner, db|
      runner.run "B"
      runner.run "B"
      runner.completed.should eq [B]

      runner.run
      log(db).should eq ["up b", "up a", "up c"]
    end
  end

  it "rolls back the most recent migration by default" do
    with_migrations do |runner|
      runner.run
      runner.rollback
      runner.completed.should eq [A, B]
    end
  end

  it "rolls back only the named migration" do
    with_migrations do |runner|
      runner.run
      runner.rollback "A"
      runner.completed.should eq [B, C]
      runner.rollback B
      runner.completed.should eq [C]
    end
  end

  it "redoes only one migration" do
    with_migrations do |runner, db|
      runner.run "A"
      runner.run "B"
      runner.redo
      runner.redo "A"

      log(db).should eq ["up a", "up b", "down b", "up b", "down a", "up a"]
      runner.completed.should eq [A, B]
    end
  end

  it "does not record a migration that fails" do
    with_migrations do |runner, _, dir|
      write_migration dir, B, up: "CREATE TABLE nope(", down: ""

      expect_raises(SQLite3::Exception) { runner.run }
      runner.completed.should eq [A]
    end
  end

  it "raises when the migration can't be determined" do
    with_migrations [A, B, "2026_01_04_00_00_00_000000000-B"] do |runner|
      expect_raises(Stitch::MigrationRunner::Error, "No migration to roll back") { runner.rollback }
      expect_raises(Stitch::MigrationRunner::Error, "has not been run") { runner.rollback "A" }
      expect_raises(Stitch::MigrationRunner::Error, "No migration named") { runner.run "Nope" }
      expect_raises(Stitch::MigrationRunner::Error, "Multiple migrations") { runner.run "B" }
      runner.completed.should be_empty
    end
  end

  it "accepts directory names that don't use the generated timestamp format" do
    with_migrations ["001_users", "002-posts"] do |runner|
      runner.available.should eq ["001_users", "002-posts"]
      runner.run "posts"
      runner.completed.should eq ["002-posts"]
    end
  end
end
