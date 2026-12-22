# frozen_string_literal: true

require "etc"

module Lyn
  # Linux: takes from this process, for good, everything but what rendering a page needs. The kernel then refuses the
  # rest (seccomp), whatever the code does: opening a file, a folder or a connection, starting a program, changing or
  # deleting a file, reading or signalling another process. Lyn::RemoteDemo's process does this before the first line of
  # a demo runs, when everything Lyn needs is loaded.
  #
  # A list of the calls that may go on, not of harmful ones. A call that isn't on it fails with EPERM, as if the user
  # wasn't allowed to.
  module RemoteDemoFilter
    # name => its number on x86_64 and on aarch64 (nil: not there)
    ALLOWED = {
      # Files and pipes that are open already
      read: [0, 63], write: [1, 64], readv: [19, 65], writev: [20, 66], close: [3, 57], fstat: [5, 80], lseek: [8, 62],
      # Memory
      mmap: [9, 222], mprotect: [10, 226], munmap: [11, 215], mremap: [25, 216], brk: [12, 214], madvise: [28, 233],
      # Threads of this process, and waiting
      futex: [202, 98], set_robust_list: [273, 99], rseq: [334, 293], sched_yield: [24, 124], sched_getaffinity: [204, 123],
      membarrier: [324, 283], restart_syscall: [219, 128], poll: [7, nil], ppoll: [271, 73], select: [23, nil], pselect6: [270, 72],
      epoll_wait: [232, nil], epoll_pwait: [281, 22], epoll_ctl: [233, 21], eventfd2: [290, 19], pipe2: [293, 59],
      nanosleep: [35, 101], clock_nanosleep: [230, 115], timer_create: [222, 107], timer_settime: [223, 110], timer_delete: [226, 111],
      # Signals within it
      rt_sigaction: [13, 134], rt_sigprocmask: [14, 135], rt_sigreturn: [15, 139], sigaltstack: [131, 132], exit: [60, 93], exit_group: [231, 94],
      # Time, and what it knows of itself
      clock_gettime: [228, 113], clock_getres: [229, 114], gettimeofday: [96, 169], time: [201, nil], times: [100, 153], getrusage: [98, 165],
      getpid: [39, 172], gettid: [186, 178], getppid: [110, 173], getuid: [102, 174], geteuid: [107, 175], getgid: [104, 176], getegid: [108, 177],
      getrandom: [318, 278], sysinfo: [99, 179], getcwd: [79, 17]
    }.freeze
    # Allowed when an argument is what it must be: [numbers, which argument, how it is compared, with what]
    CLONE = [56, 220].freeze # with CLONE_THREAD: a thread, not a process
    CLONE3 = [435, 435].freeze # its flags can't be seen: "not there", and the C library uses clone
    TGKILL = [234, 131].freeze # to this process
    PRLIMIT = [302, 261].freeze # of this process
    IOCTL = [16, 29].freeze # what IO#tty? and IO#nread ask
    # A file's flags, and a copy of its number. Not F_SETOWN and F_SETSIG: with them the kernel sends a signal, KILL too,
    # to any process of the same user
    FCNTL = [72, 25].freeze
    FCNTL_COMMANDS = [0, 1, 2, 3, 4, 1030].freeze # F_DUPFD, F_GETFD, F_SETFD, F_GETFL, F_SETFL, F_DUPFD_CLOEXEC

    MACHINES = { "x86_64" => [0, 0xC000003E, 317, 157], "aarch64" => [1, 0xC00000B7, 277, 167], "arm64" => [1, 0xC00000B7, 277, 167] }.freeze

    LOAD = 0x20 # A = the word at k
    EQUAL = 0x15
    AT_LEAST = 0x35
    ANY_BIT = 0x45
    RETURN = 0x06
    ALLOW = 0x7FFF0000
    KILL = 0x80000000
    FAIL = 0x00050000 # with an errno
    EPERM = 1
    ENOSYS = 38
    CLONE_THREAD = 0x10000

    module_function

    # The filter as the kernel's struct sock_filter[], for a process id
    def program(machine, pid)
      which, arch, = MACHINES.fetch(machine)
      ops = [[LOAD, 0, 0, 4], [EQUAL, 1, 0, arch], [RETURN, 0, 0, KILL], [LOAD, 0, 0, 0]]
      ops += [[AT_LEAST, 0, 1, 0x40000000], [RETURN, 0, 0, FAIL | EPERM]] if which.zero? # (x32's numbers mean other calls)
      only = lambda do |numbers, argument, compare, values|
        checks = values.flat_map { |value| [[compare, 0, 1, value], [RETURN, 0, 0, ALLOW]] }
        ops.push([EQUAL, 0, checks.length + 2, numbers[which]], [LOAD, 0, 0, 16 + (8 * argument)], *checks, [RETURN, 0, 0, FAIL | EPERM])
      end
      ALLOWED.each_value { |numbers| ops.push([EQUAL, 0, 1, numbers[which]], [RETURN, 0, 0, ALLOW]) if numbers[which] }
      only.call(CLONE, 0, ANY_BIT, [CLONE_THREAD])
      only.call(TGKILL, 0, EQUAL, [pid])
      only.call(PRLIMIT, 0, EQUAL, [0])
      only.call(IOCTL, 1, EQUAL, [0x5401, 0x541B])
      only.call(FCNTL, 1, EQUAL, FCNTL_COMMANDS)
      ops.push([EQUAL, 0, 1, CLONE3[which]], [RETURN, 0, 0, FAIL | ENOSYS], [RETURN, 0, 0, FAIL | EPERM])
      ops
    end

    # Puts it on every thread of this process. Raises when the system can't
    def apply!(machine = Etc.uname[:machine])
      raise NotImplementedError, "there is no filter for #{machine} processors" unless MACHINES.key?(machine)
      _, _, seccomp, prctl = MACHINES[machine]
      ops = program(machine, Process.pid)
      code = ops.map { |op| op.pack("SCCL") }.join
      call(prctl, 38, 1, 0, 0, 0) # PR_SET_NO_NEW_PRIVS
      # (as an address: syscall takes a string only as text, up to its first NUL. Both stay in a variable, so that they are
      # still there when the kernel reads them)
      filter = [ops.length, address_of(code)].pack("Sx6Q")
      call(seccomp, 1, 1, address_of(filter)) # SECCOMP_SET_MODE_FILTER, for all threads (TSYNC)
      raise NotImplementedError, "the filter does nothing" unless refused?
    end

    def address_of(bytes)
      [bytes].pack("P").unpack1("Q")
    end

    # A last look: whether opening a folder that everybody may open is refused now
    def refused?
      File.open("/") { false }
    rescue Errno::EPERM
      true
    end

    def call(number, *arguments)
      old, $VERBOSE = $VERBOSE, nil # (Ruby advises against syscall)
      Kernel.syscall(number, *arguments)
    ensure
      $VERBOSE = old
    end
  end
end
