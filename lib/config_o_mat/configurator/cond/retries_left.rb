# frozen_string_literal: true

# Copyright 2021 Teak.io, Inc.
#
# Licensed under the Apache License, Version 2.0 (the "License");
# you may not use this file except in compliance with the License.
# You may obtain a copy of the License at
#
#     https://www.apache.org/licenses/LICENSE-2.0
#
# Unless required by applicable law or agreed to in writing, software
# distributed under the License is distributed on an "AS IS" BASIS,
# WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
# See the License for the specific language governing permissions and
# limitations under the License.

require 'lifecycle_vm/cond_base'

module ConfigOMat
  module Cond
    class RetriesLeft < LifecycleVM::CondBase
      reads :error_op, :retries_left, :applying_profile

      # @return [:retry, :resume, :fail]
      def call
        # After first run, only a refresh fails with no profile being applied. Go back to running and let the next
        # refresh try again, instead of exiting and re-receiving every profile on restart.
        if applying_profile.nil?
          logger&.error(:refresh_failed, state: error_op.state_name, op: error_op.op.name, errors: error_op.errors)
          return :resume
        end

        logger&.error(:retry_from_failure, state: error_op.state_name, op: error_op.op.name, errors: error_op.errors)

        # If we're out of retries, well, no more retrying
        if retries_left.zero?
          logger&.error(:cannot_retry, reason: 'out of retries')
          return :fail
        end

        :retry
      end
    end
  end
end
