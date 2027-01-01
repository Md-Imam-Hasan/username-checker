require "test_helper"

class UserGeneratorTest < ActiveSupport::TestCase
  test "inserts a full batch of unique users" do
    assert_difference -> { User.count }, 1_000 do
      capture_io { UserGenerator.generate(1_000) }
    end

    assert_equal User.count, User.distinct.count(:username)
  end
end
