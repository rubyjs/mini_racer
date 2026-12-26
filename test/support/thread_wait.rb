# frozen_string_literal: true

module ThreadWait
  WAIT_TIMEOUT = 10

  # Only use this after a readiness handshake, or when the call under test is
  # the thread's first blocking operation. Check the innermost frame to avoid
  # mistaking a blocking Ruby callback for the native wait that follows it.
  private def wait_for_block(thread, method = nil)
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + WAIT_TIMEOUT
    loop do
      status = thread.status
      if status == "sleep" &&
           (!method || thread.backtrace_locations&.first&.base_label == method)
        return
      end
      if !status || Process.clock_gettime(Process::CLOCK_MONOTONIC) >= deadline
        raise "thread did not block in #{method || "MiniRacer"} (#{status.inspect})"
      end
      Thread.pass
    end
  end
end
