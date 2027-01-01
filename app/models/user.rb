class User < ApplicationRecord
  BLOOM_FILTER_LOCK = Mutex.new

  validates :username, presence: true

  validate :unique_username_with_bloom

  # Process-wide filter of known usernames, built from the users table on
  # first use rather than at boot, so Rails can start (and run db:create /
  # db:prepare) before the table exists.
  def self.bloom_filter
    @bloom_filter || BLOOM_FILTER_LOCK.synchronize do
      @bloom_filter ||= BloomFilter.new(expected_size: 100_000, fp_prob: 0.001)
    end
  end

  private

  def unique_username_with_bloom
    return if username.blank?

    if User.bloom_filter.include?(username.downcase)
      if User.where(username: username).exists?
        errors.add(:username, "is already taken")
      end
    else
      User.bloom_filter.add(username.downcase)
    end
  end
end
