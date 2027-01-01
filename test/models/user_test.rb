require "test_helper"

class UserTest < ActiveSupport::TestCase
  test "requires a username" do
    user = User.new(username: "")

    assert_not user.valid?
    assert_includes user.errors[:username], "can't be blank"
  end

  test "accepts a new username and adds it to the Bloom filter" do
    name = unique_name

    assert_not User.bloom_filter.include?(name)
    assert User.new(username: name).valid?
    assert User.bloom_filter.include?(name)
  end

  test "rejects a username saved earlier" do
    existing = User.create!(username: unique_name)
    duplicate = User.new(username: existing.username)

    assert_not duplicate.valid?
    assert_includes duplicate.errors[:username], "is already taken"
  end

  test "rejects a username that was in the database when the filter was built" do
    duplicate = User.new(username: users(:alice).username)

    assert_not duplicate.valid?
    assert_includes duplicate.errors[:username], "is already taken"
  end

  test "accepts a name the filter reports but the database does not have" do
    name = unique_name
    User.bloom_filter.add(name)

    assert User.new(username: name).valid?
  end

  private

  def unique_name
    "user_#{SecureRandom.hex(8)}"
  end
end
