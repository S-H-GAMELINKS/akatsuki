class PostSummaryJob < ApplicationJob
  queue_as :default

  def perform(post)
    post.update!(summary: "#{post.body.to_s.size} characters, summarized by #{self.class.name}")
  end
end
