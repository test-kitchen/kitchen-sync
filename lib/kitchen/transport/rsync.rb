#
# Copyright:: 2014-2016, Noah Kantrowitz
#
# Licensed under the Apache License, Version 2.0 (the "License");
# you may not use this file except in compliance with the License.
# You may obtain a copy of the License at
#
# http://www.apache.org/licenses/LICENSE-2.0
#
# Unless required by applicable law or agreed to in writing, software
# distributed under the License is distributed on an "AS IS" BASIS,
# WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
# See the License for the specific language governing permissions and
# limitations under the License.
#

require "English"
require "base64" unless defined?(Base64)
require "benchmark" unless defined?(Benchmark)
require "shellwords" unless defined?(Shellwords)

require "kitchen/transport/ssh"
require "net/ssh" unless defined?(Net::SSH)

require "kitchen-sync/core_ext"

module Kitchen
  module Transport
    class Rsync < Ssh
      def finalize_config!(instance)
        super.tap do
          if defined?(Kitchen::Verifier::Inspec) && instance.verifier.is_a?(Kitchen::Verifier::Inspec)
            instance.verifier.send(:define_singleton_method, :runner_options_for_rsync) do |config_data|
              runner_options_for_ssh(config_data)
            end
          end
        end
      end

      # Core constructs Ssh::Connection directly.
      def create_new_connection(options, &block)
        cleanup!
        @connection_options = options
        @connection = self.class::Connection.new(options, &block)
      end

      class Connection < Ssh::Connection
        def upload(locals, remote)
          if @rsync_failed || !File.exist?("/usr/bin/rsync")
            logger.debug("[rsync] Rsync already failed or not installed, not trying it")
            return super
          end

          locals = Array(locals)
          # Never run --delete against the cache.
          directories, remaining = locals.partition do |path|
            File.directory?(path) && File.basename(path) != "cache"
          end
          return super(locals, remote) if directories.empty?

          unless rsync(directories, remote)
            logger.warn("[rsync] rsync failed (#{$CHILD_STATUS}), using SCP instead")
            @rsync_failed = true
            remaining = locals
          end

          super(remaining, remote) unless remaining.empty?
        end

        # Copy your SSH identity, creating a new one if needed
        def copy_identity
          return if @copied_identity

          key = agent_identity
          identity = Shellwords.escape("#{key.ssh_type} #{Base64.strict_encode64(key.to_blob)}")
          session.exec! <<-EOT
            test -e ~/.ssh || mkdir ~/.ssh
            test -e ~/.ssh/authorized_keys || touch ~/.ssh/authorized_keys
            if ! grep -Fq #{identity} ~/.ssh/authorized_keys ; then
              chmod go-w ~ ~/.ssh ~/.ssh/authorized_keys ; \
              echo #{identity} >> ~/.ssh/authorized_keys
            fi
          EOT
          @copied_identity = true
        end

        def ssh_args
          args = %w{ -o UserKnownHostsFile=/dev/null }
          args += %w{ -o StrictHostKeyChecking=no }
          args += %w{ -o IdentitiesOnly=yes } if options[:keys]
          args += %W{ -o LogLevel=#{logger.debug? ? "VERBOSE" : "ERROR"} }
          args += %W{ -o ForwardAgent=#{options[:forward_agent] ? "yes" : "no"} } if options.key?(:forward_agent)
          Array(options[:keys]).each { |ssh_key| args += %W{ -i #{ssh_key}} }
          args += %W{ -p #{session.options[:port]}}
        end

        private

        def agent_identity
          agent = Net::SSH::Authentication::Agent.connect
          agent.identities.first || raise("No SSH identities found. Please run ssh-add.")
        ensure
          agent.close if agent
        end

        # rsync parses -e itself. Double a literal quote inside a quoted argument.
        def ssh_command
          args = ssh_args.map { |arg| "'#{arg.gsub("'", "''")}'" }
          "ssh #{args.join(" ")}"
        end

        def rsync(directories, remote)
          copy_identity
          destination = "#{session.options[:user]}@#{session.host}:#{remote}"
          flags = logger.debug? ? "-azvv" : "-az"
          success = nil
          time = Benchmark.realtime do
            success = system("/usr/bin/rsync", "-e", ssh_command, flags, "--delete", "--", *directories, destination)
          end
          logger.info(format("[rsync] Time taken to upload %s to %s: %.2f sec", directories.join(";"), destination, time))
          success
        end
      end
    end
  end
end
