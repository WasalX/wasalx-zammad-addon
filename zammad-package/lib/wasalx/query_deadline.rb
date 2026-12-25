# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (c) 2026 WasalX

module Wasalx
  # One time budget for all heavy reads of a request. The database limit alone starts again for each statement.
  module QueryDeadline
    QUERY_BUDGET_MS = 8000

    private

    def within_deadline(message)
      ActiveRecord::Base.transaction do
        @query_deadline = monotonic_ms + QUERY_BUDGET_MS
        limit_next_query!
        yield
      end
    rescue ActiveRecord::QueryCanceled
      raise Client::TemporaryRequestFailed, message
    end

    # Call before each heavy statement: it may only use what the earlier ones left.
    def limit_next_query!
      remaining = @query_deadline - monotonic_ms
      raise ActiveRecord::QueryCanceled, 'Query budget is used up' unless remaining.positive?

      ActiveRecord::Base.connection.execute("SET LOCAL statement_timeout = #{remaining}")
    end

    def monotonic_ms
      Process.clock_gettime(Process::CLOCK_MONOTONIC, :millisecond)
    end
  end
end
