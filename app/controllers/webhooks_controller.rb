# frozen_string_literal: true

class WebhooksController < ApplicationController
  skip_forgery_protection

  def github
    return head :unauthorized unless valid_signature?(request)

    event = request.headers["X-GitHub-Event"]
    payload = JSON.parse(request.raw_post)

    if event == "issue_comment"
      handle_issue_comment(payload)
    end

    head :ok
  rescue JSON::ParserError
    head :bad_request
  end

  private

  def handle_issue_comment(payload)
    body = payload.dig("comment", "body").to_s.downcase
    return unless body.include?("@pr-review-bot1")

    # For PR comments, GitHub sends issue with a pull_request key
    pull_request = payload.dig("issue", "pull_request")
    return unless pull_request

    pr_number = payload.dig("issue", "number")

    # Repo full name is in repository.full_name
    full_repo = payload.dig("repository", "full_name")
    return unless full_repo && pr_number

    ReviewPullRequestJob.perform_later(full_repo, pr_number)
  end

  def valid_signature?(request)
    secret = ENV["GITHUB_WEBHOOK_SECRET"]
    return true if secret.to_s.empty? # allow local/dev when no secret configured

    signature = request.headers["X-Hub-Signature-256"]
    return false if signature.blank?

    digest = OpenSSL::Digest.new("sha256")
    expected = "sha256=" + OpenSSL::HMAC.hexdigest(digest, secret, request.raw_post)
    ActiveSupport::SecurityUtils.secure_compare(expected, signature)
  end
end
