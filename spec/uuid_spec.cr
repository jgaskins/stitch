require "./spec_helper"

TEST_DB.exec <<-SQL
  CREATE TABLE documents (
    id TEXT PRIMARY KEY NOT NULL,
    parent_id TEXT,
    name TEXT NOT NULL
  )
SQL

# UUIDs that sort in the order of the numbers. `UUID.v7` only does that for ones
# generated in different milliseconds.
private def uuid(number : Int) : UUID
  UUID.new("00000000-0000-7000-8000-%012d" % number)
end

private struct Document
  include Stitch::Model

  getter id : UUID
  getter parent_id : UUID?
  getter name : String
end

private struct PlainDocument
  include DB::Serializable

  getter id : UUID
  getter parent_id : UUID?
  getter name : String
end

private struct DocumentQuery < Stitch::QueryBuilder(Document)
  table "documents"

  def create(name : String, id : UUID = UUID.v7, parent_id : UUID? = nil) : Document
    insert id: id, parent_id: parent_id, name: name
  end

  def create(documents : Array({id: UUID, name: String})) : Array(Document)
    insert documents
  end

  def upsert(id : UUID, name : String, parent_id : UUID) : Document
    insert(
      values: {id: id, name: name},
      on_conflict: Stitch::ConflictHandler.new("id", do: Stitch::Update.new(set: {parent_id: parent_id})),
    )
  end

  def with_id(id : UUID | Array(UUID))
    where(id: id)
  end

  def with_raw_id(id : UUID)
    where("id = $1 OR parent_id = $1", [id])
  end

  def after(id : UUID)
    where { |document| document.id > id }
  end

  def without(ids : Array(UUID))
    where { |document| document.id.not_in?(ids) }
  end

  def with_parent_id(parent_id : UUID?)
    where(parent_id: parent_id)
  end

  def children_of(parents : self)
    where(parent_id: parents.subquery("id"))
  end

  def move_to(parent_id : UUID?) : Array(Document)
    update parent_id: parent_id
  end

  def in_order
    order_by id: :asc
  end

  def ids_and_parents
    fetch "id, parent_id", as: {UUID, UUID?}
  end

  def last_id : UUID?
    scalar "max(id)", as: UUID?
  end

  def any_id : UUID
    scalar "id", as: UUID
  end
end

private struct PlainDocumentQuery < Stitch::QueryBuilder(PlainDocument)
  table "documents"
end

private struct RenameDocument < Stitch::Query
  def call(id : UUID, name : String) : PlainDocument
    write "UPDATE documents SET name = ? WHERE id = ?", name, id
    read_one "SELECT * FROM documents WHERE id = ?", id, as: PlainDocument
  end
end

describe "UUID support" do
  before_each { TEST_DB.exec "DELETE FROM documents" }

  it "stores them as lowercase, hyphenated TEXT" do
    id = UUID.new("0193F5A0-ABCD-7000-8000-00000000000A")
    DocumentQuery.new.create("Doc", id: id)

    TEST_DB.query_one("SELECT typeof(id), id FROM documents", as: {String, String})
      .should eq({"text", "0193f5a0-abcd-7000-8000-00000000000a"})
  end

  it "reads them into models, including when they're nil" do
    parent = DocumentQuery.new.create("Parent", id: uuid(1))
    child = DocumentQuery.new.create("Child", id: uuid(2), parent_id: parent.id)

    parent.id.should be_a UUID
    parent.parent_id.should be_nil
    child.parent_id.should eq parent.id
    DocumentQuery.new.in_order.to_a.should eq [parent, child]
  end

  it "works with DB::Serializable and Stitch::Query" do
    document = DocumentQuery.new.create("Old")

    RenameDocument[document.id, "New"].name.should eq "New"
    PlainDocumentQuery.new.first.id.should eq document.id
  end

  it "can be used in where clauses" do
    a, b, c = DocumentQuery.new.create([
      {id: uuid(1), name: "a"},
      {id: uuid(2), name: "b"},
      {id: uuid(3), name: "c"},
    ])
    child = DocumentQuery.new.create("child", id: uuid(4), parent_id: a.id)
    documents = DocumentQuery.new.in_order

    documents.with_id(b.id).to_a.should eq [b]
    documents.with_id([a.id, c.id]).to_a.should eq [a, c]
    documents.with_raw_id(a.id).to_a.should eq [a, child]
    documents.after(b.id).to_a.should eq [c, child]
    documents.without([a.id, child.id]).to_a.should eq [b, c]
    documents.with_parent_id(a.id).to_a.should eq [child]
    documents.with_parent_id(nil).to_a.should eq [a, b, c]
    documents.children_of(DocumentQuery.new.with_id(a.id)).to_a.should eq [child]
  end

  it "can be used in updates and conflict handlers" do
    parent = DocumentQuery.new.create("Parent")
    child = DocumentQuery.new.create("Child")

    DocumentQuery.new.with_id(child.id).move_to(parent.id).map(&.parent_id).should eq [parent.id]
    DocumentQuery.new.with_id(child.id).move_to(nil).map(&.parent_id).should eq [nil]
    DocumentQuery.new.upsert(child.id, "Child", parent.id).parent_id.should eq parent.id
  end

  it "can be selected without a model" do
    DocumentQuery.new.last_id.should be_nil
    expect_raises(DB::NoResultsError) { DocumentQuery.new.any_id }

    parent = DocumentQuery.new.create("Parent", id: uuid(1))
    child = DocumentQuery.new.create("Child", id: uuid(2), parent_id: parent.id)

    DocumentQuery.new.in_order.ids_and_parents.to_a.should eq [{parent.id, nil}, {child.id, parent.id}]
    DocumentQuery.new.last_id.should eq child.id
    DocumentQuery.new.in_order.any_id.should eq parent.id
  end

  it "raises if the column doesn't contain a UUID" do
    TEST_DB.exec "INSERT INTO documents (id, name) VALUES ('nope', 'Doc')"

    expect_raises(DB::MappingException, /UUID/) { DocumentQuery.new.first }
  end
end
