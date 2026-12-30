require "dotenv"
require "./migration_runner"
require "./schema_generator"

USAGE = <<-TEXT
  Usage: stitch-migration COMMAND [NAME]

  Commands:
    g NAME            Generate a migration
    run [NAME]        Run the named migration (default: all pending)
    rollback [NAME]   Roll back the named migration (default: most recent)
    redo [NAME]       Roll back and rerun the named migration (default: most recent)

  The database is specified by the DATABASE_URL environment variable. After each
  command except `g`, its structure is written to db/schema.sql.
  TEXT

Dotenv.load?

formatter = Log::Formatter.new { |entry, io| io << entry.message.rstrip }
Log.setup do |c|
  backend = Log::IOBackend.new(formatter: formatter, dispatcher: :sync)
  c.bind "migrations", :info, backend
  c.bind "sql", :info, backend
end

command = ARGV[0]?
name = ARGV[1]?

if command.in?("-h", "--help", "help")
  puts USAGE
  exit
end

abort USAGE if ARGV.size > 2 || !command.in?("g", "run", "rollback", "redo")

if command == "g"
  abort USAGE unless name
  unless name.matches? /\A\w[\w-]*\z/
    abort "Migration names can only contain letters, numbers, underscores, and dashes"
  end
  puts "Generated #{Stitch::Migration.generate(name)}"
  exit
end

url = ENV["DATABASE_URL"]? || abort "DATABASE_URL must be set"

begin
  DB.open url do |db|
    migrations = Stitch::MigrationRunner.new(db)

    case command
    when "run"      then name ? migrations.run(name) : migrations.run
    when "rollback" then migrations.rollback name
    when "redo"     then migrations.redo name
    end

    begin
      Stitch::SchemaGenerator.new(db).save_schema
    rescue ex : File::Error
      # The migrations did run, and production servers often can't write here
      STDERR.puts "Warning: could not save the schema: #{ex.message}"
    end
  end
rescue ex : Stitch::Error | SQLite3::Exception
  abort "Error: #{ex.message}"
rescue DB::ConnectionRefused
  abort "Error: could not open the database specified by DATABASE_URL"
end
