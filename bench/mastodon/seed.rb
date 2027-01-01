# frozen_string_literal: true

# Benchmark data (run with bin/rails runner; services.rb setup)
#
# Create USERS local users, each with POSTS public statuses. Used to measure the public timeline, user pages and the
# user's statuses list (API). The random seed is fixed so the content is the same however many times it is created
USERS = Integer(ENV.fetch("BENCH_USERS", "20"))
POSTS = Integer(ENV.fetch("BENCH_POSTS", "100"))

srand(20_261_223)
words = %w[akatsuki sel4 microkit ruby rails mastodon puma sidekiq redis postgres kvm cloud hypervisor
           benchmark latency throughput memory kernel driver virtio nvme timeline federation]

created = 0
USERS.times do |i|
  username = format("bench%02d", i)
  account = Account.find_local(username)
  unless account
    # The benchmark domain has no MX, so create the accounts skipping email validation (EmailMxValidator etc.)
    user = User.new(email: "#{username}@#{ENV.fetch('LOCAL_DOMAIN')}", password: SecureRandom.hex(16),
                    agreement: true, confirmed_at: Time.now.utc, approved: true,
                    account_attributes: { username: username, display_name: "Bench #{i}" })
    user.save!(validate: false)
    account = user.account
  end
  next if account.statuses.count >= POSTS

  (POSTS - account.statuses.count).times do |n|
    text = Array.new(12) { words.sample }.join(" ")
    PostStatusService.new.call(account, text: "#{text} ##{words.sample} (#{n})", visibility: :public)
    created += 1
  end
end
puts "bench seed: #{Account.local.count} local accounts, #{Status.count} statuses (#{created} new)"
puts "bench seed: account ids #{Account.local.where('username LIKE ?', 'bench%').order(:id).pluck(:id).first(3).join(', ')} ..."
