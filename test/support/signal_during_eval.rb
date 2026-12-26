# frozen_string_literal: true

require_relative "thread_wait"

module SignalDuringEval
  include ThreadWait

  # Keep a normally returning eval alive until the trap has interrupted the
  # native wait. The short Atomics wait only paces the polling callbacks; it
  # does not decide when the script can return.
  WAIT_FOR_SIGNAL = <<~JS
    {
      const waiter = new Int32Array(new SharedArrayBuffer(4));
      while (!signalDelivered()) Atomics.wait(waiter, 0, 0, 10);
    }
  JS

  # Use on the main thread of an isolated subprocess. Installs the USR1 trap
  # and returns the sender thread; evaluate WAIT_FOR_SIGNAL and join the sender.
  # The subprocess should have a watchdog in case the rendezvous regresses.
  def signal_during_eval(context)
    caller = Thread.current
    unless caller == Thread.main
      raise "signals must be handled on the main thread"
    end
    ready = Queue.new
    acknowledged = Queue.new
    started = delivered = false
    context.attach(
      "signalDelivered",
      proc do
        ready << true unless started
        started = true
        delivered
      end
    )
    Signal.trap(:USR1) do
      probe =
        begin
          context.eval("0")
        rescue MiniRacer::RuntimeError => error
          error
        end
      if probe == 0
        # A polling callback won the race to the GVL. Try the next wait.
        acknowledged << false
      elsif probe.is_a?(MiniRacer::RuntimeError) &&
            probe.message == "context is busy running JavaScript"
        delivered = true
        acknowledged << true
        yield
      else
        raise "unexpected signal probe: #{probe.inspect}"
      end
    end
    Thread.new do
      ready.pop
      loop do
        wait_for_block(caller)
        Process.kill(:USR1, Process.pid)
        break if acknowledged.pop
      end
    end
  end
end
