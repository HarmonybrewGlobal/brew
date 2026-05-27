# typed: true # rubocop:todo Sorbet/StrictSigil
# frozen_string_literal: true

require "uri"
require "utils/atomgit/api"
require "utils/output"

require "system_command"

# A module that interfaces with AtomGit, code like PAT scopes, credential handling and API errors.
#
# @api internal
module AtomGit
  extend SystemCommand::Mixin
  extend Utils::Output::Mixin

  MAX_PER_PAGE = 100

  def self.issues(repo:, **filters)
    uri = url_to("repos", repo, "issues")
    uri.query = URI.encode_www_form(filters)
    API.open_rest(uri)
  end

  def self.search_issues(query, **qualifiers)
    json = search("issues", query, **qualifiers)
    json.fetch("items", [])
  end

  def self.create_issue(repo, title, body)
    url = "#{API_URL}/repos/#{repo}/issues"
    data = { "title" => title, "body" => body }
    API.open_rest(url, data:, scopes: CREATE_ISSUE_FORK_OR_PR_SCOPES)["html_url"]
  end

  def self.repository(user, repo)
    API.open_rest(url_to("repos", user, repo))
  end

  def self.issues_for_formula(name, tap:, tap_remote_repo: tap&.full_name, state: nil, type: nil)
    return [] unless tap_remote_repo

    search_issues(name, repo: tap_remote_repo, state:, type:, in: "title")
  end

  sig { returns(T::Hash[String, T.untyped]) }
  def self.user
    @user ||= API.open_rest("#{API_URL}/user")
  end

  sig { params(repo: String, user: String).returns(T::Hash[String, T.untyped]) }
  def self.permission(repo, user)
    # AtomGit may not have a direct equivalent, return a default
    { "permission" => "read" }
  end

  sig { params(repo: String, user: T.nilable(String)).returns(T::Boolean) }
  def self.write_access?(repo, user = nil)
    # For AtomGit, assume write access if credentials are present
    API.credentials.present?
  end

  def self.print_pull_requests_matching(query, only = nil)
    open_or_closed_prs = search_issues(query, is: only, type: "pr", user: "")

    open_prs, closed_prs = open_or_closed_prs.partition { |pr| pr["state"] == "open" }
                                             .map { |prs| prs.map { |pr| "#{pr["title"]} (#{pr["html_url"]})" } }

    if open_prs.present?
      ohai "Open pull requests"
      open_prs.each { |pr| puts pr }
    end

    if closed_prs.present?
      puts if open_prs.present?

      ohai "Closed pull requests"
      closed_prs.take(20).each { |pr| puts pr }

      puts "..." if closed_prs.count > 20
    end

    puts "No pull requests found for #{query.inspect}" if open_prs.blank? && closed_prs.blank?
  end

  sig { params(repo: String, org: T.nilable(String)).returns(T::Hash[String, T.untyped]) }
  def self.create_fork(repo, org: nil)
    url = "#{API_URL}/repos/#{repo}/forks"
    data = {}
    data[:namespace] = org if org
    scopes = CREATE_ISSUE_FORK_OR_PR_SCOPES
    API.open_rest(url, data:, scopes:)
  end

  sig { params(repo: String, org: T.nilable(String)).returns(T::Boolean) }
  def self.fork_exists?(repo, org: nil)
    _, reponame = repo.split("/")

    username = org || API.open_rest(url_to("user")) { |json| json["login"] }
    begin
      API.open_rest(url_to("repos", username, reponame))
      true
    rescue API::HTTPNotFoundError
      false
    end
  end

  sig { params(repo: String, title: String, head: String, base: String, body: String).returns(T::Hash[String, T.untyped]) }
  def self.create_pull_request(repo, title, head, base, body)
    url = "#{API_URL}/repos/#{repo}/pulls"
    data = { title:, body:, head:, base:, prune_source_branch: true, labels: "bump-formula-pr" }
    scopes = CREATE_ISSUE_FORK_OR_PR_SCOPES
    API.open_rest(url, data:, scopes:)
  end

  # We default to private if we aren't sure or if the AtomGit API is disabled.
  sig { params(full_name: String).returns(T::Boolean) }
  def self.private_repo?(full_name)
    uri = url_to "repos", full_name
    API.open_rest(uri) { |json| json.fetch("private", true) }
  rescue API::HTTPNotFoundError
    true
  end

  def self.search_query_string(*main_params, **qualifiers)
    params = main_params

    from = qualifiers.fetch(:from, nil)
    to = qualifiers.fetch(:to, nil)

    params << if from && to
      "created:#{from}..#{to}"
    elsif from
      "created:>=#{from}"
    elsif to
      "created:<=#{to}"
    end

    params += qualifiers.except(:args, :from, :to).flat_map do |key, value|
      Array(value).map { |v| "#{key.to_s.tr("_", "-")}:#{v}" }
    end

    "q=#{URI.encode_www_form_component(params.compact.join(" "))}&per_page=#{MAX_PER_PAGE}"
  end

  def self.url_to(*subroutes)
    URI.parse([API_URL, *subroutes].join("/"))
  end

  def self.search(entity, *queries, **qualifiers)
    uri = url_to "search", entity
    uri.query = search_query_string(*queries, **qualifiers)
    API.open_rest(uri)
  end

  def self.pull_request_title_regex(name, version = nil)
    return /(^|\s)#{Regexp.quote(name)}(:|,|\s|$)/i if version.blank?

    /(^|\s)#{Regexp.quote(name)}(:|,|\s)(.*\s)?#{Regexp.quote(version)}(:|,|\s|$)/i
  end

  sig {
    params(name: String, tap_remote_repo: String, version: T.nilable(String))
      .returns(T::Array[T::Hash[String, String]])
  }
  def self.fetch_open_pull_requests(name, tap_remote_repo, version: nil)
    return [] if tap_remote_repo.blank?

    # Bust the cache every three minutes.
    cache_expiry = 3 * 60
    cache_epoch = Time.now - (Time.now.to_i % cache_expiry)
    cache_key = "#{tap_remote_repo}_#{cache_epoch.to_i}"

    @open_pull_requests ||= T.let({}, T.nilable(T::Hash[String, T.untyped]))
    @open_pull_requests[cache_key] ||= begin
      url = url_to("repos", tap_remote_repo, "pulls")
      additional_query_params = "state=open&sort=created&direction=desc"

      pull_requests = []
      API.paginate_rest(url, additional_query_params:, per_page: MAX_PER_PAGE) do |result|
        pull_requests.concat(result)
      end
      pull_requests.map do |pr|
        pr.merge({
          "html_url" => pr["html_url"] || "#{API_URL.gsub('/api/v5', '')}/#{tap_remote_repo}/pulls/#{pr["number"]}",
          "state"    => pr.fetch("state", "open").downcase,
        })
      end
    end

    regex = pull_request_title_regex(name, version)
    @open_pull_requests[cache_key].select { |pr| regex.match?(pr["title"]) }
  rescue API::RateLimitExceededError => e
    opoo e.message
    []
  end

  sig {
    params(name: String, tap_remote_repo: String, state: T.nilable(String), version: T.nilable(String))
      .returns(T::Array[T::Hash[String, T.untyped]])
  }
  def self.fetch_pull_requests(name, tap_remote_repo, state: nil, version: nil)
    return [] if Homebrew::EnvConfig.no_atomgit_api?

    return fetch_open_pull_requests(name, tap_remote_repo, version:) if state == "open"

    regex = pull_request_title_regex(name, version)

    # Reference: https://docs.atomgit.com/docs/apis/get-api-v-5-repos-owner-repo-pulls
    url = url_to("repos", tap_remote_repo, "pulls")

    params = []
    params << "state=#{state}" if state.present?
    params << "sort=created"
    params << "direction=desc"
    additional_query_params = params.join("&")

    pull_requests = []
    API.paginate_rest(url, additional_query_params:, per_page: MAX_PER_PAGE) do |result|
      pull_requests.concat(result)
    end

    pull_requests.select! { |pr| regex.match?(pr["title"]) }

    pull_requests.map do |pr|
      pr.merge({
        "html_url" => pr["html_url"] || "#{API_URL.gsub('/api/v5', '')}/#{tap_remote_repo}/pulls/#{pr["number"]}",
        "state"    => pr.fetch("state", "open").downcase,
      })
    end
  rescue API::RateLimitExceededError => e
    opoo e.message
    pull_requests || []
  end

  # Check for duplicate pull requests that modify the same file.
  #
  # Exits the process on duplicates if `strict` or both `version` and
  # `official_tap`, otherwise warns.
  #
  # @api internal
  sig {
    params(
      name:            String,
      tap_remote_repo: String,
      file:            String,
      quiet:           T::Boolean,
      state:           T.nilable(String),
      version:         T.nilable(String),
      official_tap:    T::Boolean,
      strict:          T::Boolean,
    ).void
  }
  def self.check_for_duplicate_pull_requests(name, tap_remote_repo, file:, quiet: false, state: nil,
                                             version: nil, official_tap: true, strict: false)
    pull_requests = fetch_pull_requests(name, tap_remote_repo, state:, version:)

    pull_requests.select! do |pr|
      get_pull_request_changed_files(
        tap_remote_repo, pr["number"]
      ).any? { |f| f["filename"] == file }
    end
    return if pull_requests.blank?

    confidence = version ? "are" : "might be"
    duplicates_message = <<~EOS
      These #{"#{state} " if state}pull requests #{confidence} duplicates:
      #{pull_requests.map { |pr| "#{pr["title"]} #{pr["html_url"]}" }.join("\n")}
    EOS
    error_message = <<~EOS
      Duplicate PRs must not be opened.
      Manually open these PRs if you are sure that they are not duplicates (and tell us that in the PR).
    EOS

    if strict || (version && official_tap)
      odie <<~EOS
        #{duplicates_message.chomp}
        #{error_message}
      EOS
    elsif !official_tap
      opoo duplicates_message
    elsif quiet
      opoo error_message
    else
      opoo <<~EOS
        #{duplicates_message.chomp}
        #{error_message}
      EOS
    end
  end

  sig { params(tap_remote_repo: String, pull_request: T.any(String, Integer)).returns(T::Array[T.untyped]) }
  def self.get_pull_request_changed_files(tap_remote_repo, pull_request)
    files = []
    # atomgit查询pr的文件列表接口不支持分页
    result = API.open_rest(url_to("repos", tap_remote_repo, "pulls", pull_request, "files"))
    files.concat(result)
  rescue API::HTTPNotFoundError
    []
  end

  sig { params(tap_remote_repo: String, org: T.nilable(String)).returns(T::Array[String]) }
  def self.forked_repo_info!(tap_remote_repo, org: nil)
    response = create_fork(tap_remote_repo, org:)
    # AtomGit API responds immediately but fork takes a few seconds to be ready.
    sleep 1 until fork_exists?(tap_remote_repo, org:)
    remote_url = if system("git", "config", "--local", "--get-regexp", "remote..*.url", "git@atomgit.com:.*")
      response.fetch("ssh_url")
    else
      add_auth_token_to_url!(response.fetch("html_url"))
    end
    username = response.fetch("owner", {}).fetch("login", nil) || response.fetch("namespace", {}).fetch("path", nil)
    [remote_url, username]
  end

  MAXIMUM_OPEN_PRS = 15

  sig { params(tap: T.nilable(Tap)).returns(T::Boolean) }
  def self.too_many_open_prs?(tap)
    # We don't enforce unofficial taps.
    return false if tap.nil? || !tap.official?

    # For AtomGit, we don't enforce this limit
    false
  end
end
