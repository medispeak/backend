require "test_helper"

module Admin
  class AiConfigTest < ActionDispatch::IntegrationTest
    include Devise::Test::IntegrationHelpers

    setup do
      @admin = create(:user)
      @admin.update!(admin: true)
      sign_in(@admin)

      # Seed one of each so index/show pages render real rows.
      @provider = create(:ai_provider)
      @model = create(:ai_model, ai_provider: @provider)
      @assignment = create(:model_assignment, ai_model: @model)
      @account = create(:account)
      @usage_event = create(:usage_event, account: @account)
    end

    test "ai_providers index renders" do
      get admin_ai_providers_path
      assert_response :success
    end

    test "ai_providers new renders" do
      get new_admin_ai_provider_path
      assert_response :success
    end

    test "ai_providers show does not leak the api_key" do
      get admin_ai_provider_path(@provider)
      assert_response :success
      assert_not_includes response.body, @provider.api_key
    end

    test "ai_models index renders" do
      get admin_ai_models_path
      assert_response :success
    end

    # Configuring an assignment means finding the models that can serve one
    # function. Typed into the search box as `ocr:` / `asr:` / `structuring:`.
    test "ai_models index filters by the function a model can serve" do
      asr = create(:ai_model, ai_provider: @provider, display_name: "Whispery",
                              capabilities: { "accepts_audio" => true, "can_transcribe" => true })
      vision = create(:ai_model, ai_provider: @provider, display_name: "Seer",
                                 capabilities: { "supports_vision" => true })

      create(:ai_model, ai_provider: @provider, display_name: "Writer", capabilities: { "can_structure" => true })

      get admin_ai_models_path(search: "inference:")
      assert_response :success
      assert_includes response.body, "Writer"
      assert_not_includes response.body, "Seer"
      assert_not_includes response.body, "Whispery"

      get admin_ai_models_path(search: "ocr:")
      assert_response :success
      assert_includes response.body, "Seer"
      assert_not_includes response.body, "Whispery"

      get admin_ai_models_path(search: "asr:")
      assert_response :success
      assert_includes response.body, "Whispery"
      assert_not_includes response.body, "Seer"
    end

    test "ai_models index names the functions each model can serve, readably" do
      create(:ai_model, ai_provider: @provider, display_name: "Dual",
                        capabilities: { "can_structure" => true, "supports_vision" => true })

      get admin_ai_models_path
      assert_response :success
      # The cell itself, not just the words appearing somewhere on the page —
      # and not a raw Ruby array, which is what Field::String renders for one.
      assert_includes response.body.gsub(/\s+/, " "), "structuring, ocr"
      assert_not_includes response.body, "[&quot;structuring&quot;"
    end

    test "model_assignments index renders" do
      get admin_model_assignments_path
      assert_response :success
    end

    test "additional inference checkboxes show provider, API name, and inputs for active inference models only" do
      flags = { supports_vision: true, can_structure: true }
      model = create(:ai_model, ai_provider: @provider, api_model_id: "read-v2", display_name: "Reader",
                     capabilities: flags)
      writer = create(:ai_model, ai_provider: @provider, api_model_id: "text-v1", capabilities: { can_structure: true })
      create(:ai_model, capabilities: flags, active: false)
      create(:ai_model, ai_provider: create(:ai_provider, active: false), capabilities: flags)
      create(:ai_model, ai_provider: create(:ai_provider, kind: "sarvam"), capabilities: flags)
      create(:ai_model, capabilities: { supports_vision: true })
      get new_admin_model_assignment_path
      assert_response :success
      assert_select "input[type=checkbox][name='model_assignment[inference_model_ids][]']", count: 2
      assert_not_includes response.body, @provider.api_key
      assert_select "label[for='model_assignment_inference_model_ids_#{writer.id}']",
                    text: "#{@provider.name} · text-v1 · Text only"
      assert_select "label[for='model_assignment_inference_model_ids_#{model.id}']",
                    text: "#{@provider.name} · Reader / read-v2 · Text and images"
    end

    test "inference checkboxes round-trip, retain selection order and preserve unrelated options when cleared" do
      capabilities = { supports_vision: true, can_structure: true }
      @model.update!(capabilities: capabilities)
      extras = create_list(:ai_model, 2, ai_provider: @provider, capabilities: capabilities).reverse
      ids = extras.map(&:id)
      options = { "vertex_project" => "my-project" }

      post admin_model_assignments_path, params: {
        model_assignment: {
          scope_type: "Account", scope_id: @account.id, function: "inference",
          ai_model_id: @model.id, fallback_ai_model_id: "", options: options.to_json,
          inference_model_ids: [ "", *ids.map(&:to_s) ]
        }
      }
      assert_response :redirect
      row = ModelAssignment.find_by!(scope_type: "Account", scope_id: @account.id, function: "inference")
      assert_equal options.merge("inference_model_ids" => ids), row.options
      get edit_admin_model_assignment_path(row)
      assert_response :success
      assert_select "input[type=checkbox][checked]" do |checked|
        assert_equal ids.map(&:to_s), checked.map { |node| node["value"] }
      end
      assert_select "textarea[name='model_assignment[options]']" do |textarea|
        assert_equal options, JSON.parse(textarea.text)
      end
      patch admin_model_assignment_path(row), params: { model_assignment: { inference_model_ids: [ "" ] } }
      assert_response :redirect
      assert_equal options, row.reload.options

      [ [ @model.id ], [ "#{ids.first}x" ], [ ids.first, ids.first ] ].each do |invalid|
        patch admin_model_assignment_path(row), params: { model_assignment: { inference_model_ids: invalid } }
        assert_response :unprocessable_entity
        assert_equal options, row.reload.options
      end
    end

    test "inference model assignments still validate raw options when no checkbox field is submitted" do
      capabilities = { supports_vision: true, can_structure: true }
      @model.update!(capabilities: capabilities)
      extra = create(:ai_model, capabilities: capabilities)
      row = create(:model_assignment, function: "inference", ai_model: @model)
      options = { "inference_model_ids" => [ extra.id ] }
      patch admin_model_assignment_path(row), params: { model_assignment: { options: options.to_json } }
      assert_response :redirect
      assert_equal options, row.reload.options
      patch admin_model_assignment_path(row), params: {
        model_assignment: { options: { inference_model_ids: [ extra.id.to_s ] }.to_json }
      }
      assert_response :unprocessable_entity
      assert_equal options, row.reload.options
    end

    test "inference choices never change the options of other assignment functions" do
      {
        "asr" => { "asr_mode" => "translate" },
        "ocr" => { "ocr_mode" => "extract_and_structure" },
        "structuring" => { "max_tokens" => 1024 }
      }.each do |function, options|
        patch admin_model_assignment_path(@assignment), params: {
          model_assignment: { function: function, options: options.to_json, inference_model_ids: [ "", @model.id ] }
        }
        assert_response :redirect
        assert_equal options, @assignment.reload.options
        get edit_admin_model_assignment_path(@assignment)
        assert_response :success
        assert_select "textarea[name='model_assignment[options]']" do |textarea|
          assert_equal options, JSON.parse(textarea.text)
        end
      end
    end

    test "accounts index renders" do
      get admin_accounts_path
      assert_response :success
    end

    test "accounts show renders" do
      get admin_account_path(@account)
      assert_response :success
    end

    test "usage_events index renders" do
      get admin_usage_events_path
      assert_response :success
    end

    test "usage_events show renders" do
      get admin_usage_event_path(@usage_event)
      assert_response :success
    end

    # ------------------------------------------------- jsonb round-trip
    # The admin form edits jsonb columns as raw JSON text. These replay the
    # exact requests from the 2026-08-16 incident, where "options"=>"{}"
    # (a String) was persisted as a JSON string scalar and broke every ASR
    # call in production.

    test "creating a model_assignment with options as JSON text stores a JSON object" do
      account = create(:account)

      post admin_model_assignments_path, params: {
        model_assignment: {
          scope_type: "Account", scope_id: account.id, function: "asr",
          ai_model_id: @model.id, fallback_ai_model_id: "", options: "{}"
        }
      }
      assert_response :redirect

      created = ModelAssignment.find_by!(scope_type: "Account", scope_id: account.id, function: "asr")
      assert_equal({}, created.options)
      assert_equal "object", jsonb_typeof("model_assignments", "options", created.id)
      assert_nothing_raised { Llm::ConfigResolver.call(function: :asr, account: account) }
    end

    test "updating a model_assignment with options as JSON text stores a JSON object" do
      patch admin_model_assignment_path(@assignment), params: {
        model_assignment: {
          scope_type: "System", scope_id: "", function: "asr",
          ai_model_id: @model.id, fallback_ai_model_id: "", options: '{"asr_mode": "translate"}'
        }
      }
      assert_response :redirect

      @assignment.reload
      assert_equal({ "asr_mode" => "translate" }, @assignment.options)
      assert_equal "object", jsonb_typeof("model_assignments", "options", @assignment.id)
      assert_equal :translate, Llm::ConfigResolver.call(function: :asr).asr_mode
    end

    test "updating a model_assignment with non-object JSON re-renders the form with an error" do
      patch admin_model_assignment_path(@assignment), params: {
        model_assignment: { options: "[1, 2]" }
      }
      assert_response :unprocessable_entity
      assert_includes response.body, "must be a JSON object"
      assert_equal({}, @assignment.reload.options)
    end

    test "model_assignment edit form renders options as valid JSON, not Ruby inspect" do
      @assignment.update!(options: { "asr_mode" => "translate" })

      get edit_admin_model_assignment_path(@assignment)
      assert_response :success
      assert_select "textarea[name='model_assignment[options]']" do |textarea|
        assert_equal({ "asr_mode" => "translate" }, JSON.parse(textarea.text))
      end
    end

    test "updating an ai_model with capabilities as JSON text stores a JSON object" do
      patch admin_ai_model_path(@model), params: {
        ai_model: { capabilities: '{"accepts_audio": true, "can_transcribe": true}' }
      }
      assert_response :redirect

      @model.reload
      assert_equal({ "accepts_audio" => true, "can_transcribe" => true }, @model.capabilities)
      assert_equal "object", jsonb_typeof("ai_models", "capabilities", @model.id)
      assert @model.capability?(:can_transcribe)
    end

    test "ai_model edit form renders capabilities as valid JSON" do
      get edit_admin_ai_model_path(@model)
      assert_response :success
      assert_select "textarea[name='ai_model[capabilities]']" do |textarea|
        assert_equal @model.capabilities, JSON.parse(textarea.text)
      end
    end

    test "non-admin users are redirected away from admin" do
      sign_out(@admin)
      plain_user = create(:user)
      sign_in(plain_user)

      get admin_ai_providers_path
      assert_response :redirect
    end

    private

    def jsonb_typeof(table, column, id)
      ActiveRecord::Base.connection.select_value(
        "SELECT jsonb_typeof(#{column}) FROM #{table} WHERE id = #{id.to_i}"
      )
    end
  end
end
