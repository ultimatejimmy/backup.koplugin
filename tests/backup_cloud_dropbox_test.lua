require("tests/spec_helper")

local Dropbox = require("backup_cloud_dropbox")
local OAuth = require("backup_cloud_oauth")
local Constants = require("backup_constants")

describe("backup_cloud_dropbox", function()
    describe("isConfigured", function()
        before_each(function()
            OAuth.clearTokens(Constants.CLOUD_PROVIDERS.DROPBOX)
        end)

        after_each(function()
            OAuth.clearTokens(Constants.CLOUD_PROVIDERS.DROPBOX)
        end)

        it("returns false when no tokens are stored", function()
            assert.is_false(Dropbox.isConfigured())
        end)

        it("returns true when an access token is stored", function()
            OAuth.saveTokens(Constants.CLOUD_PROVIDERS.DROPBOX, {
                access_token = "sl.fake_dropbox_access_token_12345",
                refresh_token = "fake_refresh_token_67890",
                expires_in = 14400,
            })
            assert.is_true(Dropbox.isConfigured())
        end)
    end)

    describe("Driver registration and methods", function()
        it("provides all required driver interfaces", function()
            assert.is_function(Dropbox.isConfigured)
            assert.is_function(Dropbox.upload)
            assert.is_function(Dropbox.download)
            assert.is_function(Dropbox.list)
            assert.is_function(Dropbox.delete)
            assert.is_function(Dropbox.testConnection)
        end)
    end)

    describe("resolveFolderPath and resolveFilePath", function()
        it("normalizes forward slashes, backslashes, and multi-level paths", function()
            assert.equals("", Dropbox._resolveFolderPath(""))
            assert.equals("", Dropbox._resolveFolderPath("/"))
            assert.equals("", Dropbox._resolveFolderPath("\\"))
            assert.equals("/koreader_backups", Dropbox._resolveFolderPath("koreader_backups"))
            assert.equals("/mine/koreader kindle/backup", Dropbox._resolveFolderPath("/mine/koreader kindle/backup/"))
            assert.equals("/mine/koreader kindle/backup", Dropbox._resolveFolderPath([[\mine\koreader kindle\backup\]]))
            assert.equals("/mine/koreader kindle/backup", Dropbox._resolveFolderPath("///mine//koreader kindle///backup///"))
        end)

        it("resolves full file path accurately", function()
            assert.equals("/backup.zip", Dropbox._resolveFilePath("", "backup.zip"))
            assert.equals("/mine/koreader kindle/backup/backup.zip", Dropbox._resolveFilePath([[\mine\koreader kindle\backup\]], "backup.zip"))
            assert.equals("/mine/koreader kindle/backup/backup.zip", Dropbox._resolveFilePath("/mine/koreader kindle/backup/", "/tmp/backup.zip"))
        end)
    end)

    describe("Large file chunked upload dispatch", function()
        it("routes archives >140MB to uploadChunkedSession and <=140MB to uploadSingle", function()
            local orig_tok = OAuth.getValidAccessToken

            OAuth.getValidAccessToken = function(prov, cb)
                cb(true, "mock_valid_token")
            end

            local first_request_url = nil
            Dropbox._doDropboxRequest = function(req)
                if not first_request_url then
                    first_request_url = req.url
                end
                return true, 200, {}, "HTTP/1.1 200 OK", '{"session_id":"fake_sess_123"}'
            end

            local small_file = "/tmp/test_dbx_small.zip"
            local large_file = "/tmp/test_dbx_large.zip"
            os.execute("truncate -s 10M " .. small_file)
            os.execute("truncate -s 150M " .. large_file)

            -- Test small payload (10 MB <= 140 MB threshold): hits /files/upload
            first_request_url = nil
            Dropbox.upload(small_file, {})
            assert.is_not_nil(first_request_url)
            assert.is_truthy(first_request_url:match("/files/upload$"))

            -- Test large payload (150 MB > 140 MB threshold): hits /files/upload_session/start
            first_request_url = nil
            Dropbox.upload(large_file, {})
            assert.is_not_nil(first_request_url)
            assert.is_truthy(first_request_url:match("/files/upload_session/start$"))

            -- Clean up
            os.remove(small_file)
            os.remove(large_file)
            Dropbox._doDropboxRequest = nil
            OAuth.getValidAccessToken = orig_tok
        end)
    end)
end)
