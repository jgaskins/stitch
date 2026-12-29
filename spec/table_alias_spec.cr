require "./spec_helper"

private struct AliasedPostQuery < Stitch::QueryBuilder(Post)
  table "posts", as: "p"

  def create(title : String)
    insert(title: title, body: "body")
  end

  def titled(title : String)
    where { |post| post.title == title }
  end

  def with_comments_by(author : String)
    inner_join("comments", as: "c", on: "c.post_id = p.id")
      .where("c.author": author)
  end

  def with_comments
    inner_join("comments", as: "c", on: "c.post_id = p.id")
      .fetch("#{select_columns}, #{CommentQuery.new.select_columns("c")}", as: {Post, Comment})
  end

  def retitle(title : String)
    update(title: title)
  end

  def append_to_title(suffix : String)
    update(set: "title = p.title || ?", args: [suffix] of Stitch::Value)
  end

  def remove
    delete
  end
end

private struct DerivedTagQuery < Stitch::QueryBuilder(Tag)
  table "(SELECT 1 AS id, 'derived' AS name)", as: "t"

  def named(name : String)
    where { |tag| tag.name == name }
  end
end

describe "Stitch::QueryBuilder table aliases" do
  before_each { clear_tables }

  it "inserts and selects records" do
    post = AliasedPostQuery.new.create("a")
    AliasedPostQuery.new.create("b")

    AliasedPostQuery.new.titled("a").to_a.should eq [post]
    AliasedPostQuery.new.titled("a").first.should eq post
    AliasedPostQuery.new.titled("a").count.should eq 1
  end

  it "checks whether records exist" do
    AliasedPostQuery.new.create("a")

    AliasedPostQuery.new.titled("a").any?.should be_true
    AliasedPostQuery.new.titled("b").any?.should be_false
  end

  it "joins other tables" do
    post = AliasedPostQuery.new.create("a")
    AliasedPostQuery.new.create("b")
    comment = CommentQuery.new.create(post.id, "Hi", "Alice")

    AliasedPostQuery.new.with_comments_by("Alice").to_a.should eq [post]
    AliasedPostQuery.new.with_comments_by("Alice").any?.should be_true
    AliasedPostQuery.new.with_comments.to_a.should eq [{post, comment}]
  end

  it "combines queries" do
    a = AliasedPostQuery.new.create("a")
    b = AliasedPostQuery.new.create("b")

    (AliasedPostQuery.new.titled("a") | AliasedPostQuery.new.titled("b")).to_a.should eq [a, b]
  end

  it "updates only matching records" do
    AliasedPostQuery.new.create("a")
    AliasedPostQuery.new.create("b")

    AliasedPostQuery.new.titled("a").retitle("c").map(&.title).should eq ["c"]
    AliasedPostQuery.new.titled("c").append_to_title("!").map(&.title).should eq ["c!"]
    AliasedPostQuery.new.map(&.title).sort.should eq ["b", "c!"]
  end

  it "deletes only matching records" do
    AliasedPostQuery.new.create("a")
    AliasedPostQuery.new.create("b")

    AliasedPostQuery.new.titled("a").remove
    AliasedPostQuery.new.map(&.title).should eq ["b"]
  end

  it "selects from a subquery" do
    DerivedTagQuery.new.named("derived").map(&.name).should eq ["derived"]
    DerivedTagQuery.new.named("derived").any?.should be_true
    DerivedTagQuery.new.named("nope").any?.should be_false
  end
end
