require "spec_helper"
require "kitchen"
require "kitchen/transport/rsync"

describe Kitchen::Transport::Rsync do
  subject(:transport) { described_class.new }

  it "is a subclass of Kitchen::Transport::Ssh" do
    expect(described_class.ancestors).to include(Kitchen::Transport::Ssh)
  end

  it "defines a Connection class that inherits from Ssh::Connection" do
    expect(described_class::Connection.ancestors).to include(Kitchen::Transport::Ssh::Connection)
  end

  describe "upload" do
    let(:connection) { transport.connection(hostname: "test.invalid", username: "user", port: 2222, password: "private-value") }
    let(:scp) { instance_double(Net::SCP) }
    let(:ssh) { instance_double(Net::SSH::Connection::Session, scp: scp, host: "test.invalid", options: { user: "user", port: 2222 }) }
    let(:key) { double("public key", ssh_type: "ssh-ed25519", to_blob: "test") }
    let(:agent) { instance_double(Net::SSH::Authentication::Agent, identities: [key], close: nil) }
    let(:transfer) { double("SCP transfer", wait: nil) }

    before do
      allow(File).to receive(:exist?).and_call_original
      allow(File).to receive(:exist?).with("/usr/bin/rsync").and_return(true)
      allow(Net::SSH).to receive(:start).and_return(ssh)
      allow(Net::SSH::Authentication::Agent).to receive(:connect).and_return(agent)
      allow(Kitchen.logger).to receive(:info)
      allow(Kitchen.logger).to receive(:warn)
      allow(connection).to receive(:system).and_raise("unexpected rsync invocation")
    end

    it "starts SSH on the first upload and passes the directory as one argument" do
      Dir.mktmpdir do |dir|
        source = File.join(dir, "my files")
        FileUtils.mkdir(source)
        expect(ssh).to receive(:exec!) do |command|
          expect(Shellwords.split(command)).to include("ssh-ed25519 dGVzdA==")
        end
        expect(connection).to receive(:system).with(
          "/usr/bin/rsync", "-e", /^ssh /, "-az", "--delete", "--", source, "user@test.invalid:/remote"
        ).and_return(true)
        expect(scp).to receive(:upload).with(__FILE__, "/remote", {}).and_return(transfer)

        connection.upload([source, __FILE__], "/remote")
        expect(agent).to have_received(:close)
        expect(Kitchen.logger).not_to have_received(:info).with(/private-value/)
      end
    end

    context "with an SSH key path containing spaces and quotes" do
      let(:key_path) { %q{/demo/fake 'quoted' "id".pem} }
      let(:connection) { transport.connection(hostname: "test.invalid", username: "user", port: 2222, ssh_key: key_path) }

      it "keeps the key and destination intact when rsync parses its remote shell" do
        skip "system rsync unavailable" unless File.executable?("/usr/bin/rsync")

        Dir.mktmpdir do |dir|
          recorder = File.join(dir, "ssh")
          log = File.join(dir, "arguments")
          File.write(recorder, <<~'SH')
            #!/bin/sh
            printf '%s\n' "$@" > "$SSH_LOG"
            exit 1
          SH
          File.chmod(0700, recorder)
          allow(ssh).to receive(:exec!)
          expect(connection).to receive(:system) do |*argv|
            # Only the recorder is on PATH. Its early exit triggers the SCP fallback.
            Kernel.system({ "PATH" => dir, "SSH_LOG" => log }, *argv, err: File::NULL)
          end
          expect(scp).to receive(:upload).with(dir, "/remote", { recursive: true }).and_return(transfer)

          connection.upload(dir, "/remote")
          args = File.readlines(log, chomp: true)
          ssh_args = args.take_while { |arg| arg != "rsync" }
          # Openrsync uses user@host and GNU rsync passes the user separately.
          prefix = ["-i", key_path, "-p", "2222"]
          expect(ssh_args.drop(ssh_args.index("-i"))).to eq(prefix + ["user@test.invalid"]).or eq(prefix + ["-l", "user", "test.invalid"])
          expect(args).to include("--server", /\A--delete/)
          expect(args.last).to eq("/remote")
        end
      end
    end

    it "closes the SSH agent even when no identity is available" do
      allow(agent).to receive(:identities).and_return([])
      expect { connection.upload(__dir__, "/remote") }.to raise_error(/No SSH identities/)
      expect(agent).to have_received(:close)
    end

    it "uses only SCP for files and cache without requiring an agent" do
      Dir.mktmpdir do |dir|
        cache = File.join(dir, "cache")
        FileUtils.mkdir(cache)
        expect(Net::SSH::Authentication::Agent).not_to receive(:connect)
        expect(scp).to receive(:upload).with(cache, "/remote", { recursive: true }).and_return(transfer)
        expect(scp).to receive(:upload).with(__FILE__, "/remote", {}).and_return(transfer)

        connection.upload([cache, __FILE__], "/remote")
      end
    end

    it "falls back to SCP for this and later uploads if rsync fails" do
      Dir.mktmpdir do |dir|
        allow(ssh).to receive(:exec!)
        expect(connection).to receive(:system).once.and_return(false)
        expect(scp).to receive(:upload).with(dir, "/remote", { recursive: true }).twice.and_return(transfer)

        2.times { connection.upload(dir, "/remote") }
      end
    end
  end
end
