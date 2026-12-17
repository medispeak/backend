# db/seeds.rb used to create admin@example.com with a publicly documented
# password in every environment, and `db:prepare` at boot ran it on fresh
# databases. If that account still has the default password outside a local
# development/test database, replace it with a random one nobody knows (which
# also ends its sessions and remember-me cookies) and deactivate its API
# tokens, since anyone could have signed in and minted them. An operator who
# needs the account sets a new password from the Rails console.
class RotateDefaultSeedAdminPassword < ActiveRecord::Migration[8.1]
  SEED_EMAIL = "admin@example.com"
  SEED_PASSWORD = "password123"

  def up
    return if Rails.env.local?

    row = select_one("SELECT id, encrypted_password FROM users WHERE email = #{quote(SEED_EMAIL)}")
    return unless row && Devise::Encryptor.compare(User, row["encrypted_password"], SEED_PASSWORD)

    id = row["id"].to_i
    digest = Devise::Encryptor.digest(User, SecureRandom.base58(48))
    execute <<~SQL
      UPDATE users
      SET encrypted_password = #{quote(digest)}, reset_password_token = NULL,
          reset_password_sent_at = NULL, remember_created_at = NULL, updated_at = NOW()
      WHERE id = #{id}
    SQL
    execute "UPDATE api_tokens SET active = FALSE, updated_at = NOW() WHERE user_id = #{id} AND active"
    say "Rotated the default password of seeded user #{SEED_EMAIL} and deactivated its API tokens"
  end

  def down
    # Irreversible by design: never restore a known password.
  end
end
