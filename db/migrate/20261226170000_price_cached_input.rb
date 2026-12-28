# A voice assistant sends the same long start with every step, which OpenAI bills
# at a tenth. A NULL rate means "same as other input", so prices that an operator
# set keep costing what they did.
class PriceCachedInput < ActiveRecord::Migration[8.1]
  def up
    add_column :model_prices, :cached_input_per_million, :decimal, precision: 16, scale: 8
    add_column :usage_events, :cached_input_tokens, :integer, default: 0, null: false
    add_column :usage_events, :unit_price_cached_input, :decimal, precision: 16, scale: 8
    ModelPrice.reset_column_information
    OpenaiCatalog.provision_cached_input_prices!
  end

  def down
    remove_column :usage_events, :unit_price_cached_input
    remove_column :usage_events, :cached_input_tokens
    remove_column :model_prices, :cached_input_per_million
  end
end
