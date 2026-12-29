require "./spec_helper"

private struct SubCommentQuery < Stitch::QueryBuilder(Comment)
  table "comments"

  def by(author : String)
    where(author: author)
  end

  def newest_first
    order_by("id", :desc)
  end

  def at_most(count : Int32)
    limit count
  end

  def on_published_posts
    inner_join("posts", as: "p", on: "p.id = comments.post_id").where("p.published": 1)
  end

  def on_outer_post
    where "comments.post_id = posts.id"
  end

  def post_ids
    subquery "comments.post_id"
  end
end

private struct SubPostQuery < Stitch::QueryBuilder(Post)
  table "posts"

  def titled(title : String | Array(String))
    where(title: title)
  end

  def with_id_in(subquery : Stitch::QueryBuilder::Subquery)
    where(id: subquery)
  end

  def with_id_in_and_titled(subquery : Stitch::QueryBuilder::Subquery, title : String)
    where(id: subquery, title: title)
  end

  def without_comments_by(author : String)
    where { |post| post.id.not_in?(SubCommentQuery.new.by(author).post_ids) }
  end

  def with_comments_by_or_titled(author : String, title : String)
    where { |post| post.id.in?(SubCommentQuery.new.by(author).post_ids) | (post.title == title) }
  end

  def commented_on_by(author : String)
    where_exists SubCommentQuery.new.by(author).on_outer_post.subquery("1")
  end

  def where_ids_exist_in(subquery : Stitch::QueryBuilder::Subquery)
    where_exists(id: subquery)
  end

  def at_most(count : Int32)
    limit count
  end

  def first_with_title(title : String)
    order_by("title = ?", :desc, [title]).order_by("id", "ASC")
  end

  def ids
    subquery "id"
  end

  def retitle!(title : String)
    update! title: title
  end

  def remove
    delete
  end
end

describe "Stitch::QueryBuilder subqueries" do
  a, b, c = {Post, Post, Post}.map(&.allocate)

  before_each do
    clear_tables
    a = PostQuery.new.create("a", "body", published: 1_i64)
    b = PostQuery.new.create("b", "body")
    c = PostQuery.new.create("c", "body")
    CommentQuery.new.create(a.id, "1", "Alice")
    CommentQuery.new.create(b.id, "2", "Alice")
    CommentQuery.new.create(b.id, "3", "Bob")
  end

  it "renders a subquery on its own" do
    subquery = SubCommentQuery.new.by("Alice").post_ids

    subquery.to_sql.should eq "SELECT comments.post_id FROM comments WHERE author = ?"
    subquery.values.should eq ["Alice"]
  end

  it "finds records whose column is in the results" do
    SubPostQuery.new.with_id_in(SubCommentQuery.new.by("Alice").post_ids).to_a.should eq [a, b]
    SubPostQuery.new.where_ids_exist_in(SubCommentQuery.new.by("Bob").post_ids).to_a.should eq [b]
    SubPostQuery.new.with_id_in(SubCommentQuery.new.by("Nobody").post_ids).any?.should be_false
  end

  it "supports in? and not_in? in blocks" do
    SubPostQuery.new.without_comments_by("Bob").to_a.should eq [a, c]
    SubPostQuery.new.with_comments_by_or_titled("Bob", "c").to_a.should eq [b, c]
  end

  it "supports EXISTS with a correlated subquery" do
    SubPostQuery.new.commented_on_by("Bob").to_a.should eq [b]
    SubPostQuery.new.titled("a").commented_on_by("Alice").to_a.should eq [a]
  end

  it "includes joins, ordering, and limits" do
    SubPostQuery.new.with_id_in(SubCommentQuery.new.on_published_posts.post_ids).to_a.should eq [a]

    latest = SubCommentQuery.new.by("Alice").newest_first.at_most(1).post_ids
    SubPostQuery.new.with_id_in(latest).to_a.should eq [b]
  end

  it "keeps values in order before, inside, and after the subquery" do
    subquery = SubCommentQuery.new.by("Alice").at_most(5).post_ids
    query = SubPostQuery.new.titled(%w[b c]).with_id_in_and_titled(subquery, "b").at_most(3)

    query.to_a.should eq [b]
    query.count.should eq 1
  end

  it "can be nested" do
    inner = SubPostQuery.new.with_id_in(SubCommentQuery.new.by("Alice").post_ids).titled("a").ids

    SubPostQuery.new.with_id_in(inner).to_a.should eq [a]
  end

  it "works with set operations, update!, and delete" do
    alice = SubPostQuery.new.with_id_in(SubCommentQuery.new.by("Alice").post_ids)
    bob = SubPostQuery.new.with_id_in(SubCommentQuery.new.by("Bob").post_ids)

    (alice - bob).to_a.should eq [a]
    SubPostQuery.new.without_comments_by("Alice").retitle!("z").should eq 1
    SubPostQuery.new.without_comments_by("Alice").remove
    PostQuery.new.map(&.title).should eq %w[a b]
  end

  it "keeps ORDER BY values after WHERE values" do
    query = SubPostQuery.new.first_with_title("c").titled(%w[a c]).at_most(2)

    query.to_a.should eq [c, a]
    query.count.should eq 2
    query.any?.should be_true
    SubPostQuery.new.with_id_in(query.ids).to_a.should eq [a, c]
  end
end
