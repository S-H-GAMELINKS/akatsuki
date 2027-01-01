class Post < ApplicationRecord
  has_one_attached :attachment

  # On create, broadcast the addition to people viewing the index (Turbo Streams, Action Cable) and build a summary of the body in a job (Solid Queue)
  after_create_commit -> { broadcast_append_to "posts" }
  after_create_commit -> { PostSummaryJob.perform_later(self) }
  # When the summary is ready, broadcast it to people viewing the index (Turbo Streams, Action Cable)
  after_update_commit -> { broadcast_replace_to "posts" }
end
