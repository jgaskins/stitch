require "./spec_helper"

private module Clauses
  def titled(title : String | Array(String))
    where("posts.title": title)
  end

  def newest_first
    order_by("posts.id", :desc)
  end

  def alphabetical_after(title : String)
    order_by("posts.title > ?", :desc, [title]).order_by("posts.title", :asc)
  end

  def at_most(count : Int32)
    limit count
  end

  def skip(count : Int32)
    offset count
  end
end

private struct SetPostQuery < Stitch::QueryBuilder(Post)
  include Clauses
  table "posts"

  def title_counts
    fetch("max(posts.title), count(*)", as: {String, Int64})
  end
end

private struct SetCommentWithPostQuery < Stitch::QueryBuilder({Comment, Post})
  include Clauses
  from "comments", inner_join("posts", on: "posts.id = comments.post_id")
end

private struct SetCommentQuery < Stitch::QueryBuilder(Comment)
  include Clauses
  table "comments"

  def include_post
    inner_join("posts", on: "posts.id = comments.post_id")
      .fetch("#{select_columns}, #{SetPostQuery.new.select_columns}", as: {Comment, Post})
  end
end

describe "Stitch::QueryBuilder set operations" do
  posts = [] of Post
  comments = [] of Comment

  before_each do
    clear_tables
    posts = %w[a b c d].map { |title| PostQuery.new.create(title, "body") }
    comments = posts.map { |post| CommentQuery.new.create(post.id, "on #{post.title}", "Alice") }
  end

  it "doesn't use subqueries when they aren't needed" do
    (SetPostQuery.new.titled("a") | SetPostQuery.new.titled("b")).to_sql.scan("SELECT").size.should eq 2
  end

  it "applies LIMIT and OFFSET only to the side they're on" do
    query = SetPostQuery.new

    (query.newest_first.at_most(1) | query.titled("a")).map(&.title).sort.should eq %w[a d]
    (query.titled(%w[a b]) | query.newest_first.at_most(1)).map(&.title).sort.should eq %w[a b d]
    (query.at_most(1) | query.newest_first.at_most(1)).map(&.title).sort.should eq %w[a d]
    (query.skip(3) | query.titled("a")).map(&.title).sort.should eq %w[a d]
  end

  it "supports every operation" do
    query = SetPostQuery.new

    (query - query.newest_first.at_most(1)).map(&.title).sort.should eq %w[a b c]
    (query.at_most(3) - query.titled("a")).map(&.title).sort.should eq %w[b c]
    (query.at_most(2) & query.skip(1)).map(&.title).should eq %w[b]
  end

  it "keeps values in order" do
    query = SetPostQuery.new
    lhs = query.titled(%w[a b c]).alphabetical_after("b").at_most(2).skip(1)
    rhs = query.titled(%w[c d]).alphabetical_after("c").at_most(1)

    lhs.map(&.title).should eq %w[a b]
    rhs.map(&.title).should eq %w[d]
    (lhs | rhs).map(&.title).sort.should eq %w[a b d]
    (lhs | rhs).first(2).to_a.size.should eq 2
  end

  it "allows either side to be ordered without a limit" do
    query = SetPostQuery.new

    (query.titled("a").newest_first | query.titled("b").newest_first).map(&.title).sort.should eq %w[a b]
  end

  it "populates multiple models from a limited query" do
    pairs = comments.zip(posts)

    from = SetCommentWithPostQuery.new
    (from.at_most(1) | from.newest_first.at_most(1)).to_a.sort_by(&.first.id).should eq [pairs[0], pairs[3]]
    (from.at_most(3) - from.titled("b")).to_a.sort_by(&.first.id).should eq [pairs[0], pairs[2]]
    (from.at_most(2) & from.skip(1)).to_a.should eq [pairs[1]]

    fetch = SetCommentQuery.new
    (fetch.at_most(1).include_post | fetch.skip(3).include_post).to_a.sort_by(&.first.id).should eq [pairs[0], pairs[3]]
  end

  it "doesn't add rows to limited aggregate queries" do
    query = SetPostQuery.new

    (query.titled("a").at_most(1).title_counts | query.titled("b").title_counts).to_a.sort.should eq [{"a", 1}, {"b", 1}]
  end
end
