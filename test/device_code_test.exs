defmodule AwsSsoConfigGenerator.DeviceCodeTest do
  use ExUnit.Case

  alias AwsSsoConfigGenerator.Util

  defmodule FakeOidcPlug do
    import Plug.Conn

    def init(opts), do: opts

    def call(%Plug.Conn{path_info: ["device_authorization"]} = conn, _opts) do
      body = %{
        "deviceCode" => "device-code",
        "userCode" => "ABCD-EFGH",
        "expiresIn" => 600,
        "interval" => 1,
        "verificationUri" => "https://example.awsapps.com/start/#/device",
        "verificationUriComplete" =>
          "https://example.awsapps.com/start/#/device?user_code=ABCD-EFGH"
      }

      conn
      |> put_resp_content_type("application/json")
      |> send_resp(200, JSON.encode!(body))
    end
  end

  test "the device code sign-in shows the code to compare in the browser" do
    server = start_supervised!({Bandit, plug: FakeOidcPlug, port: 0, ip: :loopback})
    {:ok, {_ip, port}} = ThousandIsland.listener_info(server)

    client =
      AWS.Client.create("test-access-key", "test-secret-key", "us-east-1")
      |> AWS.Client.put_endpoint("localhost")
      |> Map.merge(%{proto: "http", port: port})

    output =
      %AwsSsoConfigGenerator{client: client, grant_type: :device_code}
      |> Util.sso_oidc_start_authorization()
      |> Util.console_output()

    assert output =~ "https://example.awsapps.com/start/#/device?user_code=ABCD-EFGH\n"
    assert output =~ "Check that the browser shows this code: ABCD-EFGH\n"
  end

  test "the browser sign-in shows no code" do
    output =
      Util.console_output(%AwsSsoConfigGenerator{
        verification_uri_complete: "https://oidc.us-east-1.amazonaws.com/authorize"
      })

    assert output =~ "https://oidc.us-east-1.amazonaws.com/authorize\n"
    refute output =~ "this code"
  end
end
