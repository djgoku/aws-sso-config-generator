defmodule AwsSsoConfigGenerator.Util do
  require Logger

  @doc """
  Opens the given `url` in the browser.

  Taken from https://github.com/livebook-dev/livebook/blob/75e47aa59318bbc7b2cf0f423e785e4c55d55f62/lib/livebook/utils.ex#L336-L365
  """
  def browser_open(url) do
    win_cmd_args = ["/c", "start", String.replace(url, "&", "^&")]

    cmd_args =
      case :os.type() do
        {:win32, _} ->
          {"cmd", win_cmd_args}

        {:unix, :darwin} ->
          {"open", [url]}

        {:unix, _} ->
          cond do
            System.find_executable("xdg-open") -> {"xdg-open", [url]}
            # When inside WSL
            System.find_executable("cmd.exe") -> {"cmd.exe", win_cmd_args}
            true -> nil
          end
      end

    case cmd_args do
      {cmd, args} -> System.cmd(cmd, args)
      nil -> Logger.warning("could not open the browser, no open command found in the system")
    end

    :ok
  end

  def parse_args(args) do
    {parsed, _, _} =
      OptionParser.parse(args,
        strict: [
          region: :string,
          sso_region: :string,
          start_url: :string,
          help: :boolean,
          template: :string,
          out: :string,
          debug: :boolean,
          sso_session_name: :string,
          device_code: :boolean
        ],
        aliases: [r: :region, u: :start_url, h: :help, t: :template, o: :out]
      )

    parsed
  end

  def map_args(config) do
    template_file =
      Path.expand(
        Keyword.get(
          config.args,
          :template,
          Path.join(System.user_home!(), ".aws/config.template.json")
        )
      )

    output_file =
      Path.expand(
        Keyword.get(config.args, :out, Path.join(System.user_home!(), ".aws/config.generated"))
      )

    config =
      if Keyword.get(config.args, :device_code) do
        %{config | grant_type: :device_code}
      else
        config
      end

    %{config | template_file: template_file, output_file: output_file}
  end

  def get_help() do
    """
    aws-sso-config-generator #{Application.spec(:aws_sso_config_generator, :vsn)}

    Tool to generate an AWS config file (~/.aws/config) (our file is saved to ~/.aws/config.generated) after authenticating and authorizing AWS SSO IAM Identity Center.

    Source code: https://github.com/djgoku/aws-sso-config-generator

    Usage: aws-sso-config-generator [options]

    Examples:

        aws-sso-config-generator -r us-west-2 --sso-region us-east-1 -u https://<example>.awsapps.com/start/#/
        aws-sso-config-generator (Prompts for region and start url)

    Options:

    --device-code          - Grant Type of Device Code e.g.: 'urn:ietf:params:oauth:grant-type:device_code'
    --sso-session-name     - AWS SSO Session Name used in IAM Identity Center config (non-legacy)
    --sso-region           - Region where AWS access portal is hosted.
    --region|-r            - Region where AWS resources are hosted.
    --start-url|-u         - The URL for the AWS access portal
    --help|-h              - Help menu
    --template|-t          - JSON template file to re-map accounts and roles defaults to ~/.aws/config.template.json
    --out|-o               - Output file which defaults to ~/.aws/config.generated
    """
  end

  def get_start_url(config) do
    start_url =
      Keyword.get(
        config.args,
        :start_url
      ) ||
        Prompt.text("Enter sso start url (e.g.: https://<an-example.com>.awsapps.com/start/#/)")

    Map.put(config, :start_url, start_url)
  end

  def get_region(config) do
    region =
      Keyword.get(config.args, :region) ||
        Prompt.text("Enter aws region where AWS resources are hosted (e.g.: us-west-2)")

    sso_region =
      Keyword.get(config.args, :sso_region) ||
        Prompt.text("Enter aws region where AWS access portal is hosted (e.g.: us-west-2)")

    config
    |> Map.put(:region, region)
    |> Map.put(:client, %AWS.Client{region: sso_region})
    |> Map.put(:sso_region, sso_region)
  end

  def get_sso_session_name(config) do
    sso_session_name = Keyword.get(config.args, :sso_session_name)

    if sso_session_name do
      Map.put(config, :sso_session_name, sso_session_name)
    else
      config
    end
  end

  def request_until(config, expires_in) do
    case sso_oidc_create_token(config) do
      {:ok, %{"accessToken" => access_token}, _} ->
        access_token

      {:error, {:unexpected_response, %{body: body}}} ->
        case JSON.decode!(body) do
          %{"error" => "authorization_pending"} ->
            Process.sleep(config.interval * 1000)

            if expires_in > 0 do
              request_until(config, expires_in - 1)
            else
              exit(:request_exceeded_expiration)
            end

          error ->
            Logger.error("#{__MODULE__}.request_until errored with #{error}")
            exit(:request_errored)
        end
    end
  end

  def sso_oidc_register_client_config(%{grant_type: :authorization_code} = config) do
    %{
      "clientName" => config.client_name,
      "clientType" => "public",
      "grantTypes" => ["authorization_code"],
      "scopes" => ["sso:account:access"],
      "issuerUrl" => config.start_url,
      "redirectUris" => [config.authorization_redirect_uri]
    }
  end

  def sso_oidc_register_client_config(%{grant_type: _} = config) do
    %{
      "clientName" => config.client_name,
      "clientType" => "public",
      "grantTypes" => ["urn:ietf:params:oauth:grant-type:device_code"],
      "issuerUrl" => config.start_url
    }
  end

  def sso_oidc_register_client(config) do
    register_client_config = sso_oidc_register_client_config(config)

    case AWS.SSOOIDC.register_client(
           config.client,
           register_client_config,
           aws_request_options()
         ) do
      {:ok, %{"clientId" => client_id, "clientSecret" => client_secret} = register_client, _} ->
        %{
          config
          | client_id: client_id,
            client_secret: client_secret,
            register_client: register_client
        }

      error ->
        Logger.error("#{__MODULE__}.sso_oidc_register_client errored with #{inspect(error)}")
        System.halt(1)
    end
  end

  def sso_oidc_start_authorization(%{grant_type: :device_code} = config) do
    case AWS.SSOOIDC.start_device_authorization(
           config.client,
           %{
             "clientId" => config.client_id,
             "clientSecret" => config.client_secret,
             "startUrl" => config.start_url
           },
           aws_request_options()
         ) do
      {:ok,
       %{
         "deviceCode" => device_code,
         "expiresIn" => expires_in,
         "interval" => interval,
         "userCode" => user_code,
         "verificationUriComplete" => verification_uri_complete
       }, _other} ->
        %{
          config
          | device_code: device_code,
            expires_in: expires_in,
            interval: interval,
            user_code: user_code,
            verification_uri_complete: verification_uri_complete
        }

      error ->
        Logger.error("#{__MODULE__}.start_device_authorization errored with #{inspect(error)}")
        System.halt(1)
    end
  end

  def sso_oidc_start_authorization(config) do
    oidc_config = AwsSsoConfigGenerator.AuthorizationCode.create_oidc_config(config)

    {authorize_url, session_params} =
      AwsSsoConfigGenerator.AuthorizationCode.authorize_url(oidc_config)

    %{
      config
      | verification_uri_complete: authorize_url,
        authorization_code_verifier: session_params.code_verifier
    }
  end

  def sso_oidc_create_token_request(%{grant_type: :authorization_code} = config) do
    %{
      "clientId" => config.client_id,
      "clientSecret" => config.client_secret,
      "grantType" => "authorization_code",
      "code" => config.authorization_code,
      "redirectUri" => config.authorization_redirect_uri,
      "codeVerifier" => config.authorization_code_verifier,
      "url" => "https://oidc.#{config.sso_region}.amazonaws.com/token"
    }
  end

  def sso_oidc_create_token_request(%{grant_type: _} = config) do
    %{
      "clientId" => config.client_id,
      "clientSecret" => config.client_secret,
      "grantType" => "urn:ietf:params:oauth:grant-type:device_code",
      "deviceCode" => config.device_code
    }
  end

  def sso_oidc_create_token(config) do
    request = sso_oidc_create_token_request(config)

    AWS.SSOOIDC.create_token(
      config.client,
      request,
      aws_request_options()
    )
  end

  def sso_list_accounts(config, current_token) do
    case AWS.SSO.list_accounts(
           config.client,
           nil,
           current_token,
           config.access_token,
           aws_request_options()
         ) do
      {:ok, %{"accountList" => account_list} = response, _} ->
        updated_config = %{config | account_list: config.account_list ++ account_list}

        case Map.get(response, "nextToken") do
          nil -> updated_config
          next_token -> sso_list_accounts(updated_config, next_token)
        end

      {:error, {:unexpected_response, %{status_code: status_code, body: body}}} ->
        Logger.error("sso_list_accounts failed: HTTP #{status_code} - #{body}")

        System.halt(1)

      error ->
        Logger.error("sso_list_accounts failed: #{inspect(error)}")

        System.halt(1)
    end
  end

  def sso_list_account_roles(config) do
    account_roles =
      Enum.reduce(config.account_list, [], fn account, acc ->
        acc ++ sso_list_account_roles(config, Map.get(account, "accountId"))
      end)

    %{config | account_roles: account_roles}
  end

  def sso_list_account_roles(config, account_id, current_token \\ nil) do
    case AWS.SSO.list_account_roles(
           config.client,
           account_id,
           nil,
           current_token,
           config.access_token,
           aws_request_options()
         ) do
      {:ok, %{"roleList" => role_list} = response, _} ->
        case Map.get(response, "nextToken") do
          nil -> role_list
          next_token -> role_list ++ sso_list_account_roles(config, account_id, next_token)
        end

      {:error, {:unexpected_response, %{status_code: status_code, body: body}}} ->
        Logger.error(
          "sso_list_account_roles failed for account #{account_id}: HTTP #{status_code} - #{body}"
        )

        System.halt(1)

      error ->
        Logger.error("sso_list_account_roles failed for account #{account_id}: #{inspect(error)}")

        System.halt(1)
    end
  end

  def maybe_save_debug_data(config) do
    if Keyword.get(config.args, :debug) do
      debug_file = Path.expand(Path.join(System.user_home!(), ".aws/config.debug.exs"))
      Logger.debug("Debug mode enabled saving config to #{debug_file}")

      config =
        Map.take(config, [
          :account_list,
          :account_roles,
          :region,
          :start_url,
          :output_file,
          :template,
          :template_file
        ])

      File.write!(debug_file, inspect(config, limit: :infinity, printable_limit: :infinity))
    end

    config
  end

  def maybe_load_template(config) do
    if File.exists?(config.template_file) do
      Logger.info("Loaded template #{config.template_file}")
      json = File.read!(config.template_file) |> JSON.decode!()

      json =
        ["accounts", "roles"]
        |> Enum.reduce(json, fn key, json -> add_missing_template_key(json, key) end)

      Map.put(config, :template, json)
    else
      config
    end
  end

  def add_missing_template_key(json, key) do
    if is_map_key(json, key) do
      json
    else
      Map.put(json, key, %{})
    end
  end

  def duplicate_keys_with_new_keys(config) do
    account_roles =
      config.account_roles
      |> Enum.map(fn map ->
        account_id = Map.get(map, "accountId")
        role_name = Map.get(map, "roleName")

        map
        |> Map.put("accountIdNew", account_id)
        |> Map.put("roleNameNew", role_name)
      end)

    %{config | account_roles: account_roles}
  end

  def maybe_rename_accounts_and_roles(config) when map_size(config.template) == 0, do: config

  def maybe_rename_accounts_and_roles(config) do
    account_roles =
      config.account_roles
      |> Enum.map(fn account_role ->
        account_role
        |> maybe_update_account_or_role("accountId", config.template, "accounts")
        |> maybe_update_account_or_role("roleName", config.template, "roles")
      end)

    %{config | account_roles: account_roles}
  end

  def maybe_update_account_or_role(account_role, account_role_key, template, template_key) do
    account_role_key_value = Map.get(account_role, account_role_key)

    template_map = Map.get(template, template_key)

    case Map.get(template_map, account_role_key_value) do
      nil ->
        account_role

      new_value ->
        Map.put(account_role, "#{account_role_key}New", new_value)
    end
  end

  def config_template_header() do
    """
    # config generated via https://github.com/djgoku/aws-sso-config-generator
    #
    # This requires AWS CLI v2
    #
    # 1. log into aws sso via `aws sso login --profile use-any-profile-name`
    # 2. validate `AWS_PROFILE=use-any-profile-name aws sts get-caller-identity`
    """
  end

  def config_template(config, %{
        "accountId" => account_id,
        "accountIdNew" => account_id_new,
        "roleName" => role_name,
        "roleNameNew" => role_name_new
      }) do
    profile =
      if String.length(role_name_new) == 0 do
        account_id_new
      else
        "#{account_id_new}-#{role_name_new}"
      end

    config
    |> create_profile(profile, account_id, role_name, :legacy_iam_identity_center)
    |> create_profile(profile, account_id, role_name, :iam_identity_center)
  end

  def generate_config(config) do
    config =
      config.account_roles
      |> Enum.reduce(config, fn account_role, config ->
        config_template(config, account_role)
      end)

    legacy_iam_identity_center = [config_template_header()] ++ config.legacy_iam_identity_center

    iam_identity_center =
      [config_template_header()] ++
        config.iam_identity_center ++
        [
          """
          [sso-session #{config.sso_session_name}]
          sso_region = #{config.sso_region}
          sso_start_url = #{config.start_url}
          sso_registration_scopes = sso:account:access
          """
        ]

    %{
      config
      | legacy_iam_identity_center: legacy_iam_identity_center,
        iam_identity_center: iam_identity_center
    }
  end

  def create_profile(config, profile, account_id, role_name, :legacy_iam_identity_center) do
    legacy_iam_identity_center =
      """
      # AWS_CONFIG_FILE=#{config.output_file}-legacy AWS_PROFILE=#{profile} aws sts get-caller-identity
      [profile #{profile}]
      sso_start_url = #{config.start_url}
      sso_region = #{config.sso_region}
      sso_account_id = #{account_id}
      sso_role_name = #{role_name}
      region = #{config.region}
      output = json
      """

    legacy_iam_identity_center = [legacy_iam_identity_center | config.legacy_iam_identity_center]

    %{config | legacy_iam_identity_center: legacy_iam_identity_center}
  end

  def create_profile(config, profile, account_id, role_name, :iam_identity_center) do
    iam_identity_center =
      """
      # AWS_CONFIG_FILE=#{config.output_file} AWS_PROFILE=#{profile} aws sts get-caller-identity
      [profile #{profile}]
      sso_session = #{config.sso_session_name}
      sso_account_id = #{account_id}
      sso_role_name = #{role_name}
      region = #{config.region}
      output = json
      """

    iam_identity_center = [iam_identity_center | config.iam_identity_center]

    %{config | iam_identity_center: iam_identity_center}
  end

  def console_output(config) do
    """
    aws-sso-config-generator #{Application.spec(:aws_sso_config_generator, :vsn)}

    Tool to generate an AWS config file (~/.aws/config) after authenticating and authorizing AWS SSO IAM Identity Center.

    Source code: https://github.com/djgoku/aws-sso-config-generator

    Verification URI (copy and paste into browser if it doesn't open.)

      #{config.verification_uri_complete}
    #{user_code_output(config.user_code)}
    """
  end

  defp user_code_output(nil), do: ""

  defp user_code_output(user_code) do
    "\nCheck that the browser shows this code: #{user_code}\n"
  end

  def aws_request_options() do
    [
      sign_request?: false,
      enable_retries?: true,
      retry_opts: [max_retries: 20, base_sleep_time: 200, cap_sleep_time: 10_000]
    ]
  end
end
