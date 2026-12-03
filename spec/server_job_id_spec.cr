require "./spec_helper"

# MED #1: Server.valid_job_id? is the single chokepoint for job ids that
# will later be used verbatim as a `log_dir` path segment. The regex is
#   /\A[A-Za-z0-9_][A-Za-z0-9_.-]{0,127}\z/
# - first char is NOT `.`  → blocks a leading-dot segment like `.ssh`
# - allowed set excludes `/` and `\`  → blocks separators
# - explicit literal `..` reject → defense against any future regex loosening
# - cap at 128 chars → keeps audit targets and log paths reasonable
describe "CronLord::Server.valid_job_id?" do
  it "accepts ordinary ids" do
    CronLord::Server.valid_job_id?("daily-report").should be_true
    CronLord::Server.valid_job_id?("job_123").should be_true
    CronLord::Server.valid_job_id?("a").should be_true
    CronLord::Server.valid_job_id?("Report.2026").should be_true
  end

  it "rejects path separators" do
    CronLord::Server.valid_job_id?("foo/bar").should be_false
    CronLord::Server.valid_job_id?("foo\\bar").should be_false
  end

  it "rejects parent-directory traversal" do
    CronLord::Server.valid_job_id?("..").should be_false
    CronLord::Server.valid_job_id?("../evil").should be_false
    CronLord::Server.valid_job_id?("a..b").should be_false
    CronLord::Server.valid_job_id?("foo/../../tmp/x").should be_false
  end

  it "rejects a leading dot" do
    CronLord::Server.valid_job_id?(".hidden").should be_false
  end

  it "rejects empty, oversize, and whitespace ids" do
    CronLord::Server.valid_job_id?("").should be_false
    CronLord::Server.valid_job_id?("a" * 129).should be_false
    CronLord::Server.valid_job_id?("foo bar").should be_false
    CronLord::Server.valid_job_id?("foo\nbar").should be_false
  end
end
