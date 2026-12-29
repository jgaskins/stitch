require "./spec_helper"

private struct WriteTagQuery < Stitch::QueryBuilder(Tag)
  table "tags", as: "t"

  def named(name : String)
    where { |tag| tag.name == name }
  end

  def create_all(names : Array(String))
    insert names.map { |name| {name: name} }
  end

  def create_all!(names : Array(String))
    insert! names.map { |name| {name: name} }
  end

  def create_missing(names : Array(String))
    insert names.map { |name| {name: name} },
      on_conflict: Stitch::ConflictHandler.new("name", do: Stitch::DoNothing.new)
  end

  def upsert_all(names : Array(String), name_on_conflict : String)
    insert names.map { |name| {name: name} },
      on_conflict: Stitch::ConflictHandler.new("name", do: Stitch::Update.new(set: {name: name_on_conflict}))
  end
end

private struct WritePostQuery < Stitch::QueryBuilder(Post)
  table "posts"

  def create_all(posts : Array({String, String}))
    insert posts.map { |(title, body)| {title: title, body: body} }
  end

  def titled(title : String)
    where(title: title)
  end

  def revise!(title : String, body : String)
    update!(title: title, body: body)
  end

  def revise_with_tuple!(body : String)
    update!({body: body})
  end

  def shout!
    update!("title = upper(title)", "body = upper(body)")
  end

  def append!(suffix : String)
    update!(set: "title = title || ?, body = body || ?", args: [suffix, suffix] of Stitch::Value)
  end
end

private def contents
  TEST_DB.query_all "SELECT title, body FROM posts ORDER BY id", as: {String, String}
end

describe "Stitch::QueryBuilder bulk insert" do
  before_each { clear_tables }

  it "returns the inserted records" do
    posts = WritePostQuery.new.create_all([{"a", "1"}, {"b", "2"}, {"c", "3"}])

    posts.map { |post| {post.title, post.body} }.should eq [{"a", "1"}, {"b", "2"}, {"c", "3"}]
    PostQuery.new.to_a.should eq posts
  end

  it "does nothing when there are no records" do
    WriteTagQuery.new.create_all([] of String).should be_empty
    WriteTagQuery.new.create_all!([] of String).should eq 0
    WriteTagQuery.new.count.should eq 0
  end

  it "omits records skipped because of a conflict" do
    WriteTagQuery.new.create_all ["a"]

    WriteTagQuery.new.create_missing(["a", "b"]).map(&.name).should eq ["b"]
  end

  it "returns records updated because of a conflict" do
    existing = WriteTagQuery.new.create_all(["a"]).first
    tags = WriteTagQuery.new.upsert_all(["a", "b"], name_on_conflict: "updated")

    tags.map(&.name).should eq ["updated", "b"]
    tags.first.id.should eq existing.id
  end

  it "uses the current transaction" do
    Stitch.transaction do |txn|
      WriteTagQuery[txn].create_all(["a", "b"]).size.should eq 2
      txn.rollback
    end

    WriteTagQuery.new.count.should eq 0
  end
end

describe "Stitch::QueryBuilder#update!" do
  before_each do
    clear_tables
    WritePostQuery.new.create_all([{"a", "1"}, {"a", "2"}, {"b", "3"}])
  end

  it "updates only matching records, returning the count" do
    WritePostQuery.new.titled("a").revise!("c", "new").should eq 2
    contents.should eq [{"c", "new"}, {"c", "new"}, {"b", "3"}]
  end

  it "returns 0 when nothing matches" do
    WritePostQuery.new.titled("nope").revise!("c", "new").should eq 0
    contents.should eq [{"a", "1"}, {"a", "2"}, {"b", "3"}]
  end

  it "updates every record without a WHERE clause" do
    WritePostQuery.new.revise_with_tuple!("x").should eq 3
    contents.should eq [{"a", "x"}, {"a", "x"}, {"b", "x"}]
  end

  it "accepts SQL expressions" do
    WritePostQuery.new.titled("b").shout!.should eq 1
    contents.last.should eq({"B", "3"})
  end

  it "accepts SQL expressions with arguments" do
    WritePostQuery.new.titled("b").append!("!").should eq 1
    contents.last.should eq({"b!", "3!"})
  end
end
