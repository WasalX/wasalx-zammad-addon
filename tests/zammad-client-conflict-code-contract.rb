# frozen_string_literal: true

# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (c) 2026 WasalX

require 'minitest/autorun'
require_relative '../zammad-package/lib/wasalx/client'

class ZammadClientConflictCodeTest < Minitest::Test
  def setup
    ENV.update(
      'WASALX_CONTROL_URL' => 'https://control.wasalx.test',
      'WASALX_ZAMMAD_INSTANCE_ID' => 'test-instance',
      'WASALX_TENANT_ID' => 'test-tenant',
      'WASALX_SERVICE_JWT_SECRET' => 'test-secret-at-least-32-characters-long'
    )
  end

  def test_real_client_preserves_a_string_conflict_code
    expected_code = 'META_TICKET_TEMPLATE_PAYMENT_RESPONSIBILITY_REQUIRED'
    error = request_failure(Net::HTTPConflict, '409') { JSON.generate(code: expected_code) }

    assert_equal 409, error.http_status
    assert_equal expected_code, error.code
  end

  def test_real_client_discards_a_non_string_conflict_code
    error = request_failure(Net::HTTPConflict, '409') { '{"code":42}' }

    assert_equal 409, error.http_status
    assert_nil error.code
  end

  def test_real_client_discards_a_non_json_conflict_body
    error = request_failure(Net::HTTPConflict, '409') { 'not JSON' }

    assert_equal 409, error.http_status
    assert_nil error.code
  end

  def test_real_client_leaves_non_conflict_error_bodies_unread
    error = request_failure(Net::HTTPBadRequest, '400') { raise 'Unexpected non-409 response body read' }

    assert_equal 400, error.http_status
    assert_nil error.code
  end

  private

  def request_failure(response_class, code, &body)
    response = response_class.new('1.1', code, 'contract response')
    response.define_singleton_method(:body, &body)

    original_new = Net::HTTP.method(:new)
    http = original_new.call('control.wasalx.test')
    http.define_singleton_method(:start) { |&block| block.call(http) }
    http.define_singleton_method(:request) { |_request| response }
    Net::HTTP.define_singleton_method(:new) { |_host, _port| http }

    assert_raises(Wasalx::Client::PermanentRequestFailed) do
      Wasalx::Client.post('/internal/v1/zammad/ticket-templates/send', {})
    end
  ensure
    Net::HTTP.define_singleton_method(:new, original_new)
  end
end
