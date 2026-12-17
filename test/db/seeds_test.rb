require "test_helper"

# db/seeds.rb runs on every empty database (bin/docker-entrypoint runs
# db:prepare), so the admin it creates is a real login on a fresh deployment.
class SeedsTest < ActiveSupport::TestCase
  SEEDS = Rails.root.join("db/seeds.rb")

  test "SEED_ADMIN_EMAIL and SEED_ADMIN_PASSWORD replace the default admin" do
    with_env("SEED_ADMIN_EMAIL" => "ops@example.org", "SEED_ADMIN_PASSWORD" => "a-long-unique-pass") { run_seeds }

    admin = User.find_by!(email: "ops@example.org")
    assert admin.admin?
    assert admin.valid_password?("a-long-unique-pass")
    assert_not User.exists?(email: "admin@example.com"), "no default admin alongside the override"
    assert AccountCredit.exists?(account: admin.account), "the seeded admin's account gets its credits"
  end

  test "without the overrides it seeds the development defaults" do
    with_env("SEED_ADMIN_EMAIL" => nil, "SEED_ADMIN_PASSWORD" => nil) { run_seeds }

    admin = User.find_by!(email: "admin@example.com")
    assert admin.admin?
    assert admin.valid_password?("password123")
  end

  test "an existing admin keeps its password" do
    create(:user, email: "ops@example.org", password: "already-changed", admin: true)

    with_env("SEED_ADMIN_EMAIL" => "ops@example.org", "SEED_ADMIN_PASSWORD" => "something-else") { run_seeds }

    assert User.find_by!(email: "ops@example.org").valid_password?("already-changed")
  end

  test "warns in production when the default password is used" do
    Rails.stubs(:env).returns(ActiveSupport::EnvironmentInquirer.new("production"))

    _out, err = with_env("SEED_ADMIN_EMAIL" => nil, "SEED_ADMIN_PASSWORD" => nil) { run_seeds }

    assert_match(/default password/, err)
  end

  test "does not warn when SEED_ADMIN_PASSWORD is set" do
    Rails.stubs(:env).returns(ActiveSupport::EnvironmentInquirer.new("production"))

    _out, err = with_env("SEED_ADMIN_EMAIL" => nil, "SEED_ADMIN_PASSWORD" => "a-long-unique-pass") { run_seeds }

    assert_no_match(/default password/, err)
  end

  private

  def run_seeds
    capture_io { load SEEDS }
  end

  def with_env(vars)
    saved = vars.keys.to_h { |key| [ key, ENV[key] ] }
    vars.each { |key, value| value.nil? ? ENV.delete(key) : ENV[key] = value }
    yield
  ensure
    saved.each { |key, value| value.nil? ? ENV.delete(key) : ENV[key] = value }
  end
end
