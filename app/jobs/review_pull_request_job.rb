# frozen_string_literal: true

class ReviewPullRequestJob < ApplicationJob
  queue_as :default

  # @param full_repo [String] "owner/repo"
  # @param pr_number [Integer]
  def perform(full_repo, pr_number)
    ::PrAgent.new(repo: full_repo, pr_number: pr_number, logger: Rails.logger).review_pr
  end
end


