require "spec_helper"
require "kitchen"
require "kitchen/transport/sftp"

describe Kitchen::Transport::Sftp do
  subject(:transport) { described_class.new }

  it "is a subclass of Kitchen::Transport::Ssh" do
    expect(described_class.ancestors).to include(Kitchen::Transport::Ssh)
  end

  it "defines a default ruby_path config" do
    expect(transport[:ruby_path]).to eq("/opt/chef/embedded/bin/ruby")
  end

  describe "CHECKSUMS_PATH" do
    it "points at the bundled checksums.rb script" do
      expect(File).to exist(described_class::CHECKSUMS_PATH)
      expect(described_class::CHECKSUMS_PATH).to end_with("kitchen-sync/checksums.rb")
    end
  end

  describe "MAX_TRANSFERS" do
    it "is a positive integer" do
      expect(described_class::MAX_TRANSFERS).to be_a(Integer)
      expect(described_class::MAX_TRANSFERS).to be > 0
    end
  end

  describe "upload" do
    let(:transport) { described_class.new(ruby_path: "/guest ruby/bin/ruby") }
    let(:connection) { transport.connection(hostname: "test.invalid", password: "private-value") }
    let(:sftp) { instance_double(Net::SFTP::Session) }
    let(:ssh) { instance_double(Net::SSH::Connection::Session, sftp: sftp) }
    let(:stat) { double("attributes", symlink?: false) }

    before do
      allow(Net::SSH).to receive(:start).and_return(ssh)
      allow(Kitchen.logger).to receive(:info)
    end

    it "creates a missing directory and uploads its contents without running the guest helper" do
      Dir.mktmpdir do |dir|
        target = File.join("/remote", File.basename(dir))
        missing = Net::SFTP::Response.new(nil, code: Net::SFTP::Response::FX_NO_SUCH_FILE)
        allow(sftp).to receive(:lstat!).with(target).and_raise(Net::SFTP::StatusException.new(missing))
        expect(sftp).to receive(:mkdir!).with(target)
        expect(sftp).to receive(:upload!).with(dir, target, requests: described_class::MAX_TRANSFERS)

        connection.upload(dir, "/remote")
        expect(Kitchen.logger).not_to have_received(:info).with(/private-value/)
      end
    end

    it "does not treat a failed permission check as a missing path" do
      denied = Net::SFTP::Response.new(nil, code: Net::SFTP::Response::FX_PERMISSION_DENIED)
      allow(sftp).to receive(:lstat!).and_raise(Net::SFTP::StatusException.new(denied))
      expect { connection.upload(__FILE__, "/remote") }.to raise_error(Net::SFTP::StatusException)
    end

    context "with completed SFTP requests" do
      before do
        allow(sftp).to receive(:lstat!).and_return(stat)
        allow(sftp).to receive(:loop).and_yield
        allow(sftp).to receive(:pending_requests).and_return({})
        allow(ssh).to receive(:exec!).and_return({ "/stale" => "old" }.to_json)
      end

      def completed_request(type, code)
        request = Net::SFTP::Request.new(sftp, type, 1)
        allow(request).to receive(:response).and_return(Net::SFTP::Response.new(request, code: code))
        request
      end

      it "raises when the guest refuses to remove a stale file" do
        Dir.mktmpdir do |dir|
          denied = completed_request(:remove, Net::SFTP::Response::FX_PERMISSION_DENIED)
          expect(sftp).to receive(:remove).with("/remote/#{File.basename(dir)}/stale").and_return(denied)
          expect { connection.upload(dir, "/remote") }.to raise_error(Net::SFTP::StatusException, /stale/)
        end
      end

      it "accepts a stale file that has already disappeared" do
        Dir.mktmpdir do |dir|
          missing = completed_request(:remove, Net::SFTP::Response::FX_NO_SUCH_FILE)
          expect(sftp).to receive(:remove).and_return(missing)
          connection.upload(dir, "/remote")
        end
      end

      it "raises when the guest refuses to create a directory" do
        Dir.mktmpdir do |dir|
          Dir.mkdir(File.join(dir, "sub"))
          File.write(File.join(dir, "sub", "file"), "new")
          denied = completed_request(:mkdir, Net::SFTP::Response::FX_PERMISSION_DENIED)
          expect(sftp).to receive(:mkdir).and_return(denied)
          expect { connection.upload(dir, "/remote") }.to raise_error(Net::SFTP::StatusException, /sub/)
        end
      end

      it "accepts a directory created after the checksum scan" do
        Dir.mktmpdir do |dir|
          Dir.mkdir(File.join(dir, "sub"))
          File.write(File.join(dir, "sub", "file"), "new")
          allow(ssh).to receive(:exec!).and_return("{}")
          existing = completed_request(:mkdir, Net::SFTP::Response::FX_FILE_ALREADY_EXISTS)
          expect(sftp).to receive(:mkdir).and_return(existing)
          allow(stat).to receive(:directory?).and_return(true)
          expect(sftp).to receive(:upload).and_return(double("transfer", active?: false))
          connection.upload(dir, "/remote")
        end
      end
    end

    it "runs the bundled helper directly without relying on a shared guest file" do
      Dir.mktmpdir do |dir|
        local = File.join(dir, "guest's file")
        File.write(local, "unchanged")
        expect(sftp).to receive(:lstat!).with(local).once.and_return(stat)
        allow(sftp).to receive(:loop).and_yield
        expect(ssh).to receive(:exec!) do |command|
          ruby, *args = Shellwords.split(command)
          expect(ruby).to eq(transport[:ruby_path])
          expect(args).to eq(["-e", File.read(described_class::CHECKSUMS_PATH), "--", local])
          IO.popen([RbConfig.ruby, *args], &:read)
        end
        connection.upload(local, dir)
      end
    end

    it "compares existing trees using the guest Ruby, purging stale files except in cache" do
      Dir.mktmpdir do |dir|
        files = File.join(dir, "files")
        cache = File.join(dir, "cache")
        FileUtils.mkdir_p([files, cache])
        File.write(File.join(files, "same"), "kept")
        File.write(File.join(files, "changed"), "new")
        allow(sftp).to receive(:lstat!).and_return(stat)
        allow(sftp).to receive(:loop).and_yield
        trees = {
          "/remote path/files" => { "/same" => Digest::SHA1.hexdigest("kept"), "/changed" => "old", "/stale" => "old" },
          "/remote path/cache" => { "/cached" => "old" },
        }
        expect(ssh).to receive(:exec!).twice do |command|
          trees.fetch(Shellwords.split(command).last).to_json
        end
        done = double("completed transfer", active?: false)
        expect(sftp).to receive(:upload).with(File.join(files, "changed"), "/remote path/files/changed").and_return(done)
        expect(sftp).to receive(:remove).with("/remote path/files/stale").and_return(done)

        connection.upload([files, cache], "/remote path")
      end
    end
  end
end
