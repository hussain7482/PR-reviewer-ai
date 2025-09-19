# frozen_string_literal: true

require "octokit"
require "json"
require "git_diff"
require "openai"

class PrAgent
  def initialize(repo:, pr_number:, logger: Rails.logger)
    github_token = ENV["GITHUB_TOKEN"] or raise "GITHUB_TOKEN is not provided"
    openai_key = ENV["OPENAI_API_KEY"] or raise "OPENAI_API_KEY is not provided"

    Octokit.configure do |config|
      config.access_token = github_token
    end

    @client = Octokit::Client.new
    @openai = OpenAI::Client.new(access_token: openai_key)
    @repo = repo
    @pr_number = pr_number
    @logger = logger
  end

  def review_pr
    pr_details = fetch_pr_details
    diff = fetch_diff(pr_details[:owner], pr_details[:repo], pr_details[:pull_number])
    comments = analyze_diff_and_generate_comments(diff, pr_details)
    push_comments_to_github(comments)
  end

  private

  def fetch_pr_details
    @logger.debug("Fetching PR details for #{@repo}##{@pr_number}")
    pr_response = @client.pull_request(@repo, @pr_number)
    repository = pr_response[:head][:repo]
    {
      owner: repository[:owner][:login],
      repo: repository[:name],
      pull_number: @pr_number,
      title: pr_response[:title],
      description: pr_response[:body]
    }
  end

  def fetch_diff(owner, repo, pull_number)
    @logger.debug("Fetching diff for https://github.com/#{owner}/#{repo}/pull/#{pull_number}")
    @client.pull_request("#{owner}/#{repo}", pull_number, accept: "application/vnd.github.diff")
  end

  def analyze_diff_and_generate_comments(diff, pr_details)
    @logger.debug("Analyzing diff and generating comments")
    diff = GitDiff.from_string(diff)
    comments = []

    diff.files.each do |file|
      next if file.b_path == "/dev/null"

      changes = file.hunks.map do |hunk|
        [hunk.lines.map { |line| "#{line.line_number.right} #{line.content}" }]
      end.join("\n")

      prompt = create_prompt(file, pr_details, changes)
      ai_response = get_ai_response(prompt)
      comments.concat(create_comments(file, ai_response))
    end

    comments
  end

  # def create_prompt(file, pr_details, changes)
  #   "You are a senior software engineer and your task is to review pull requests.
  #   Instructions:
  #   - Provide the response in following JSON format: {\"reviews\": [{\"lineNumber\": <line_number>, \"reviewComment\": \"<review comment>\"}]}
  #   - Do not give positive comments or compliments.
  #   - Provide comments and suggestions ONLY if there is something to improve, otherwise \"reviews\" should be an empty array.
  #   - Write the comment in GitHub Markdown format.
  #   - Provide comments only for the lines that have been changed.
  #   - Changes are marked with a + or - sign at the beginning of the line.
  #   - Do not provide comments for the files which only have documentation or formatting changes.
  #   - Use the given description only for the overall context and only comment the code.
  #   - Don't comment on the same line more than once. If multiple comments are needed, combine them into one comment.
  #   - Don't provide comments for .json, .yml, or .xml type files. - Don't comment for adding a newline at the end of the file.
  #   - IMPORTANT: NEVER suggest adding comments/documention to the code. Review the following code diff in the file \"#{file.b_path}\" and take the pull request title and description into account when writing the response.
  #   - Pull request title: #{pr_details[:title]} Pull request description: --- #{pr_details[:description]} --- Git diff to review: \\\dif #{changes} \\\ "
  # end

  def create_prompt(file, pr_details, changes)
    <<~PROMPT
      You are a senior software engineer and your task is to review pull requests.

      Instructions:
      - Provide the response in the following JSON format: {"reviews": [{"lineNumber": <line_number>, "reviewComment": "<review comment>"}]}
      - Do not give positive comments or compliments.
      - Provide comments and suggestions ONLY if there is something to improve; otherwise, the "reviews" array should be empty.
      - Write the comment in GitHub Markdown format.
      - Provide comments only for the lines that have been changed.
      - Changes are marked with a + or - sign at the beginning of the line.
      - Do not provide comments for the files which only have documentation or formatting changes (e.g., README, comments, indentation).
      - Do not provide comments for .json, .yml, .xml, or any other configuration files not directly related to code changes.
      - Do not comment on changes in migration files or schema files (e.g., `db/schema.rb`), as these files are automatically modified by Rails migrations and do not require review.
      - If the code change involves updating the version number or timestamp in schema files or migration files (e.g., `db/schema.rb` or `db/migrate/[timestamp]_some_migration.rb`), do NOT leave a review comment.
      - Write your review comments only for logic, refactoring, and code improvements. NEVER suggest adding comments or documentation to the code.

      Context:
      Pull request title: #{pr_details[:title]}
      Pull request description:
      ---
      #{pr_details[:description]}
      ---

      Git diff to review:
      #{changes}
    PROMPT
  end

  def get_ai_response(prompt)
    @openai.chat(parameters: {
      model: ENV["OPENAI_API_MODEL"] || "gpt-4o-mini",
      messages: [
        { role: "system", content: prompt }
      ],
      temperature: 0.2
    })
  rescue StandardError => e
    @logger.error("Error while getting AI response: #{e.message}")
    nil
  end

  def create_comments(file, ai_response)
    comments = []
    if ai_response
      content = ai_response.dig("choices", 0, "message", "content")
      begin
        parsed = JSON.parse(content)
        Array(parsed["reviews"]).each do |comment|
          comments << { path: file.b_path, line: comment["lineNumber"], body: comment["reviewComment"] }
        end
      rescue JSON::ParserError => e
        @logger.error("AI response was not valid JSON: #{e.message}")
      end
    end
    comments
  end

  def push_comments_to_github(comments)
    return if comments.empty?

    options = { event: "COMMENT", comments: comments }
    @client.create_pull_request_review(@repo, @pr_number, options)
    @logger.info("Pushed #{comments.length} comments to GitHub")
  rescue StandardError => e
    @logger.error("Error while pushing comments to GitHub: #{e.message}")
  end
end
