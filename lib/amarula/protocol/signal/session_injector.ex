defmodule Amarula.Protocol.Signal.SessionInjector do
  @moduledoc """
  Parse an `encrypt`/`get` prekey-bundle IQ result and build outgoing sessions,
  ported from Baileys `parseAndInjectE2ESessions` (`src/Utils/signal.ts`) +
  `repository.injectE2ESession`.

  The IQ result looks like:

      <iq type=result><list>
        <user jid=...>
          <registration/>           (4-byte big-endian)
          <identity/>               (32-byte raw pubkey)
          <skey><id/><value/><signature/></skey>   (signed prekey)
          <key><id/><value/></key>                 (one-time prekey, optional)
          <error/>                  (present if no bundle for this device)
        </user>
        ...
      </list></iq>

  For each error-free `<user>` we run `SessionBuilder.init_outgoing` against the
  bundle and persist the session under the user's signal address.
  """

  require Logger

  alias Amarula.Protocol.Binary.{JID, NodeUtils}
  alias Amarula.Protocol.Signal.{LidMappingFileStore, SessionCustodian, SessionStore}

  @doc """
  Inject every session in the IQ `result` node. `creds` supplies our identity
  (via `SessionStore.build/1`); `conn` (`Amarula.Conn`) scopes where
  sessions persist.

  Returns the number of sessions injected.
  """
  @spec inject(map(), map(), Amarula.Conn.t(), reference(), :always | :if_absent) ::
          non_neg_integer()
  def inject(result, creds, conn, instance_id, mode) do
    store = SessionStore.build(creds)

    Enum.reduce(bundle_users(result), 0, fn user, count ->
      case inject_user(user, store, conn, instance_id, mode) do
        :ok -> count + 1
        _ -> count
      end
    end)
  end

  defp bundle_users(result) do
    case NodeUtils.get_binary_node_child(result, "list") do
      nil -> []
      list -> NodeUtils.get_binary_node_children(list, "user")
    end
  end

  @doc "Install only the requested device's bundle if its session is still current."
  @spec refresh(map(), map(), Amarula.Conn.t(), reference(), String.t(), binary() | nil) ::
          :ok | {:skipped, :session_changed} | {:error, term()}
  def refresh(result, creds, conn, instance_id, addr, expected) do
    user =
      Enum.find(bundle_users(result), fn user ->
        jid = NodeUtils.get_attr(user, "jid")
        JID.jid_user?(jid) and LidMappingFileStore.signal_address(conn, jid) == addr
      end)

    if user do
      inject_user(
        user,
        SessionStore.build(creds),
        conn,
        instance_id,
        {:if_current, expected},
        addr
      )
    else
      {:error, :no_bundle}
    end
  end

  @doc """
  Extract and inject a fresh E2E session from a retry `<receipt>` node carrying a
  `<keys>` bundle (ported from Baileys `extractE2ESessionFromRetryReceipt`).

  Unlike an `encrypt`/`get` IQ reply (`<list><user jid=...>`), a retry receipt
  carries `<registration/>` at the receipt root, `<identity/>`, `<skey/>`, and an
  optional `<key/>` inside `<keys>`, and names the requester via `participant` (or
  `from` for a 1:1 retry). Falls back to `inject/5` if `<list>` is present.
  """
  @spec inject_retry(map(), map(), Amarula.Conn.t(), reference()) :: non_neg_integer()
  def inject_retry(receipt, creds, conn, instance_id) do
    if NodeUtils.get_binary_node_child(receipt, "keys") do
      jid = NodeUtils.get_attr(receipt, "participant") || NodeUtils.get_attr(receipt, "from")

      with true <- is_binary(jid),
           {:ok, device} <- parse_retry_bundle(receipt),
           :ok <-
             inject_device(jid, device, SessionStore.build(creds), conn, instance_id, :always) do
        1
      else
        _ -> 0
      end
    else
      inject(receipt, creds, conn, instance_id, :always)
    end
  end

  defp inject_user(user, store, conn, instance_id, mode, addr \\ nil) do
    jid = NodeUtils.get_attr(user, "jid")

    cond do
      NodeUtils.get_binary_node_child(user, "error") != nil ->
        Logger.warning("No prekey bundle for #{jid} — skipping")
        {:error, :no_bundle}

      is_nil(jid) ->
        {:error, :no_bundle}

      true ->
        case parse_bundle(user, child_content(user, "registration")) do
          {:ok, device} -> inject_device(jid, device, store, conn, instance_id, mode, addr)
          :error -> {:error, :invalid_bundle}
        end
    end
  end

  defp inject_device(jid, device, store, conn, instance_id, mode, addr \\ nil) do
    # LID-priority: store under the recipient's LID address when mapped, so
    # the send path (which also resolves LID) finds the injected session. The
    # write goes through the record's custodian (the per-record lock).
    addr = addr || LidMappingFileStore.signal_address(conn, jid)

    case SessionCustodian.inject(instance_id, conn, addr, device, store, mode) do
      :ok ->
        Logger.debug("Injected session for #{jid} (#{addr})")
        :ok

      {:skipped, :session_exists} ->
        Logger.debug("Session for #{jid} (#{addr}) already present — inject skipped")
        :skipped

      {:skipped, :session_changed} = skipped ->
        skipped

      other ->
        Logger.warning("Inject failed for #{jid} (#{addr}): #{inspect(other)}")
        other
    end
  end

  defp parse_retry_bundle(receipt) do
    keys = NodeUtils.get_binary_node_child(receipt, "keys")

    parse_bundle(
      keys,
      child_content(receipt, "registration") || child_content(keys, "registration")
    )
  end

  defp parse_bundle(keys, reg) do
    with true <- valid_bundle_type?(child_content(keys, "type")),
         true <- is_binary(reg) and byte_size(reg) == 4,
         identity = child_content(keys, "identity"),
         true <- valid_key?(identity),
         {:ok, skey} <- parse_key(NodeUtils.get_binary_node_child(keys, "skey"), true),
         {:ok, pre_key} <-
           parse_optional_key(NodeUtils.get_binary_node_child(keys, "key")) do
      bundle = %{
        registration_id: :binary.decode_unsigned(reg, :big),
        identity_key: wire_key(identity),
        signed_pre_key: skey
      }

      {:ok, if(pre_key, do: Map.put(bundle, :pre_key, pre_key), else: bundle)}
    else
      _ -> :error
    end
  end

  defp valid_bundle_type?(nil), do: true
  defp valid_bundle_type?(<<5>>), do: true
  defp valid_bundle_type?(_), do: false

  defp parse_optional_key(nil), do: {:ok, nil}
  defp parse_optional_key(node), do: parse_key(node, false)

  defp parse_key(nil, _signed), do: :error

  defp parse_key(node, signed) do
    id = child_content(node, "id")
    val = child_content(node, "value")
    sig = child_content(node, "signature")

    cond do
      not is_binary(id) or byte_size(id) == 0 ->
        :error

      not valid_key?(val) ->
        :error

      signed and not is_binary(sig) ->
        :error

      true ->
        base = %{key_id: :binary.decode_unsigned(id, :big), public: wire_key(val)}
        {:ok, if(signed, do: Map.put(base, :signature, sig), else: base)}
    end
  end

  defp valid_key?(<<5, _::binary-size(32)>>), do: true
  defp valid_key?(<<_::binary-size(32)>>), do: true
  defp valid_key?(_), do: false

  defp child_content(node, tag) do
    case NodeUtils.get_binary_node_child(node, tag) do
      %{content: content} when is_binary(content) -> content
      _ -> nil
    end
  end

  # generateSignalPubKey: ensure 33-byte 0x05-prefixed wire form.
  defp wire_key(<<5, _::binary-size(32)>> = k), do: k
  defp wire_key(<<k::binary-size(32)>>), do: <<5>> <> k
end
