# What an account chooses to keep of its voice assistant's conversations: what
# was said goes into the existing transcript segments, what was done into steps.
class KeepConversations < ActiveRecord::Migration[8.1]
  def change
    create_table :scribe_steps do |t|
      t.references :scribe_session, null: false, foreign_key: true, index: false
      t.string :call_id
      t.string :name
      t.text :arguments
      t.text :text
      t.datetime :created_at, null: false
      t.index %i[scribe_session_id call_id], unique: true
    end
  end
end
