require "test_helper"

class SagaFlagsTest < ActiveSupport::TestCase
  self.fixture_table_names = []

  KEYS = %w[SAGA_START_ENABLED SAGA_SELLER_ENABLED SAGA_BUYER_ENABLED].freeze

  setup do
    @old = KEYS.to_h { |key| [key, ENV[key]] }
    KEYS.each { |key| ENV.delete(key) }
  end

  teardown do
    @old.each { |key, value| value ? ENV[key] = value : ENV.delete(key) }
  end

  test "both roles are off while SAGA_START_ENABLED is not true" do
    ENV["SAGA_SELLER_ENABLED"] = "true"
    ENV["SAGA_BUYER_ENABLED"] = "true"

    assert_not SagaFlags.seller?
    assert_not SagaFlags.buyer?
  end

  test "both roles default to on when SAGA_START_ENABLED is true" do
    ENV["SAGA_START_ENABLED"] = "true"

    assert SagaFlags.seller?
    assert SagaFlags.buyer?
  end

  test "each role can be turned off on its own" do
    ENV["SAGA_START_ENABLED"] = "true"
    ENV["SAGA_SELLER_ENABLED"] = "false"

    assert_not SagaFlags.seller?
    assert SagaFlags.buyer?

    ENV["SAGA_SELLER_ENABLED"] = "true"
    ENV["SAGA_BUYER_ENABLED"] = "false"

    assert SagaFlags.seller?
    assert_not SagaFlags.buyer?
  end
end
