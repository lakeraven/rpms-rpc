# frozen_string_literal: true

require "open3"

# The notes for an rpms-rpc version release (rpms-rpc#724): a host depends on a version tag, vX.Y.Z, and its release
# lists the pull requests merged since the previous version. .github/workflows/release.yml runs this on the tag.
#
#   ruby tools/release_notes.rb check <tag>   exit 1 unless <tag> is v + RpmsRpc::VERSION as that tag's commit has it
#   ruby tools/release_notes.rb notes <tag>   print the release notes (markdown) for <tag>
#
# The notes come from merged pull request titles, read from git: a squash merge's subject is the pull request's title
# followed by " (#N)", and each becomes one line linked to its pull request. A commit on main that is not a squash
# merge is listed apart by its subject and commit. The range is main's first-parent history from the previous version
# tag (the newest vX.Y.Z below this one) to the tag. Nothing here reaches the network.
module ReleaseNotes
  REPO = "lakeraven/rpms-rpc"
  VERSION_TAG = /\Av(\d+)\.(\d+)\.(\d+)\z/
  SQUASH = /\A(?<title>.+) \(#(?<pr>\d+)\)\z/
  VERSION_LINE = /^\s*VERSION\s*=\s*"(?<version>[^"]+)"/
  # GitHub refuses a release body longer than this.
  BODY_LIMIT = 125_000

  class Error < StandardError; end

  module_function

  # [major, minor, patch] for a version tag, or nil for any other name.
  def version_of(tag)
    m = VERSION_TAG.match(tag.to_s)
    m && m.captures.map(&:to_i)
  end

  # The newest version tag in TAGS that is below TAG, or nil when there is none.
  def previous(tag, tags)
    mine = version_of(tag) or raise Error, "#{tag.inspect} is not a version tag (vX.Y.Z)"
    tags.select { |t| (v = version_of(t)) && (v <=> mine).negative? }.max_by { |t| version_of(t) }
  end

  # Nil when TAG names VERSION_RB_SOURCE's version; otherwise why not.
  def mismatch(tag, version_rb_source)
    return "#{tag.inspect} is not a version tag (vX.Y.Z)" unless version_of(tag)

    version = version_rb_source.to_s[VERSION_LINE, :version]
    return "lib/rpms_rpc/version.rb sets no VERSION" unless version
    return nil if tag == "v#{version}"

    "#{tag} does not match RpmsRpc::VERSION #{version} at that commit: bump lib/rpms_rpc/version.rb to #{tag.delete_prefix('v')} " \
      "in a pull request, merge it, and tag the merge commit"
  end

  # COMMITS: [sha, subject] pairs, newest first. Returns the notes as markdown.
  def notes(tag:, previous:, commits:, repo: REPO)
    pulls, others = commits.partition { |_, subject| SQUASH.match?(subject) }
    url = "https://github.com/#{repo}"
    lines = [
      "rpms-rpc #{tag.delete_prefix('v')}. A host depends on this version by its tag:",
      "",
      "```ruby",
      "gem \"rpms-rpc\", github: \"#{repo}\", tag: \"#{tag}\"",
      "```",
      "",
      "## Pull requests merged since #{previous} (#{pulls.size})",
      ""
    ]
    lines.concat(pulls.map do |_, subject|
      m = SQUASH.match(subject)
      "- #{m[:title]} ([##{m[:pr]}](#{url}/pull/#{m[:pr]}))"
    end)
    unless others.empty?
      lines.push("", "## Other commits on main (#{others.size})", "")
      lines.concat(others.map { |sha, subject| "- #{subject} (#{url}/commit/#{sha})" })
    end
    lines.push("", "Every commit: #{url}/compare/#{previous}...#{tag}")
    body = lines.join("\n") << "\n"
    raise Error, "the notes are #{body.size} characters; GitHub takes at most #{BODY_LIMIT}" if body.size > BODY_LIMIT

    body
  end

  def git(*args)
    out, err, status = Open3.capture3("git", *args)
    raise Error, "git #{args.join(' ')} failed: #{err.lines.first.to_s.strip}" unless status.success?

    out
  end

  # [sha, subject] pairs on main's first-parent line from FROM (exclusive) to TO, newest first.
  def commits_between(from, to)
    git("log", "--first-parent", "--format=%H%x09%s", "#{from}..#{to}").lines.map { |l| l.chomp.split("\t", 2) }
  end

  def run(argv)
    command, tag = argv
    raise Error, "usage: ruby tools/release_notes.rb check|notes <vX.Y.Z>" unless %w[check notes].include?(command) && tag

    case command
    when "check"
      why = mismatch(tag, git("show", "#{tag}:lib/rpms_rpc/version.rb"))
      raise Error, why if why

      puts "EXPLICIT SUCCESS: #{tag} is RpmsRpc::VERSION at #{git('rev-parse', "#{tag}^{commit}").strip}"
    when "notes"
      prev = previous(tag, git("tag", "--list", "v*").split)
      raise Error, "no version tag is below #{tag}, so there is nothing to list from" unless prev

      print notes(tag: tag, previous: prev, commits: commits_between(prev, tag))
    end
  end
end

if $PROGRAM_NAME == __FILE__
  begin
    ReleaseNotes.run(ARGV)
  rescue ReleaseNotes::Error => e
    warn "release_notes: #{e.message}"
    exit 1
  end
end
