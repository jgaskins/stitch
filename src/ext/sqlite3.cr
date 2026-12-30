require "sqlite3"
require "uuid"

class SQLite3::Statement
  private def bind_arg(index, value : UUID)
    bind_arg(index, value.to_s)
  end
end

class SQLite3::ResultSet
  def read(type : UUID.class) : UUID
    UUID.new(read(String))
  end

  def read(type : UUID?.class) : UUID?
    read(String?).try { |value| UUID.new(value) }
  end
end
