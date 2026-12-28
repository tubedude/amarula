defmodule Amarula.Protocol.Socket.ReceiveFlowTest do
  @moduledoc """
  End-to-end tests of the receive-side handlers on `Amarula.Connection`, in the
  send_flow_test style: a real Connection driven offline via the test seams —

    * `{:inject_node, %Node{}}` — feed a synthetic inbound server frame;
    * `frame_sink` — capture every outbound node as `{:frame_out, node}`;
    * `parent_pid: self()` — receive the consumer events the handlers emit.

  Covered here: the retry/resend machinery (inbound retry receipts → resend from
  the retry cache; our own decrypt failures → retry receipt + 500 nack, with the
  count>1 <keys> escalation), notification dispatch (server_sync, encrypt/prekey
  top-up, devices, w:gp2, picture, account_sync), the tracked-IQ login bootstrap
  (prekey count → upload → finish_login → :open; digest re-upload), the offline
  batch (<ib> preview/complete), inbound presence/chatstate and receipts, and
  learning our own push name from a history sync.
  """

  use ExUnit.Case, async: false

  @moduletag :capture_log

  alias Amarula.Protocol.Auth.AuthUtils
  alias Amarula.Protocol.Binary.{JID, Node, NodeUtils}
  alias Amarula.Protocol.Crypto.Crypto
  alias Amarula.Protocol.Messages.{EditCrypto, Media, MessageEncoder}
  alias Amarula.Protocol.Proto

  alias Amarula.Protocol.Signal.{
    DeviceListCache,
    LidMappingFileStore,
    SessionInjector,
    SessionStore,
    TcTokenStore
  }

  alias Amarula.Protocol.Socket.ConnectionSupervisor
  alias Amarula.Connection

  # Obviously-fake placeholder JIDs — not real numbers.
  @jid "10000000001@s.whatsapp.net"
  @me_jid "10000000002@s.whatsapp.net"
  @server "@s.whatsapp.net"
  @bundle_path Path.expand("../../fixtures/initiator_bundle.json", __DIR__)

  defp d64(s), do: Base.decode64!(s)
  defp raw(<<5, k::binary-size(32)>>), do: k
  defp raw(<<k::binary-size(32)>>), do: k

  # Full generated creds (signed prekey WITH signature — the upload/keys-bundle
  # paths need it), plus a fake `me` and a stub ADV account for device-identity
  # encoding. `name` opt lets the push-name test start from the "~" placeholder.
  defp creds(opts) do
    AuthUtils.init_auth_creds()
    |> Map.put(:me, %{id: @me_jid, lid: nil, name: Keyword.get(opts, :name, "Tester")})
    |> Map.put(:account, %Proto.ADVSignedDeviceIdentity{details: <<1, 2, 3>>})
  end

  setup context do
    dir = Path.join(System.tmp_dir!(), "amarula_recvflow_#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf(dir) end)

    config =
      %{
        wa_websocket_url: "wss://test.example.com/ws",
        max_retries: 1,
        retry_delay: 100,
        connection_state: :connected,
        frame_sink: self(),
        profile: :"recv_#{System.unique_integer([:positive])}",
        storage: {Amarula.Storage.File, root: dir},
        auth: creds(context[:creds_opts] || [])
      }
      # Per-test connect-time flag overrides (e.g. `@tag config: %{sync_app_state: false}`).
      |> Map.merge(context[:config] || %{})

    # Real per-instance sender supervisor under the app-level InstanceRegistry, so
    # the retry-resend path (`deliver_async` → per-recipient ConversationSender)
    # runs exactly as in production.
    #
    # Everything goes under ExUnit's test supervisor (`start_supervised!`), NOT
    # `start_link` to the test process: ExUnit exits a finished test process with
    # :shutdown, so a linked Connection dies concurrently with the on_exit
    # callbacks — a `GenServer.stop` teardown then races that death and flakes on
    # the reason mismatch. The test supervisor is shut down deterministically
    # before on_exit callbacks run (so also before `File.rm_rf(dir)` above).
    instance_id = make_ref()

    start_supervised!(
      Supervisor.child_spec(
        {DynamicSupervisor,
         strategy: :one_for_one,
         name: ConnectionSupervisor.name(instance_id, :custodian_supervisor)},
        id: :custodian_supervisor
      )
    )

    sup =
      start_supervised!(
        Supervisor.child_spec(
          {DynamicSupervisor,
           strategy: :one_for_one,
           name: ConnectionSupervisor.name(instance_id, :sender_supervisor)},
          id: :sender_supervisor
        )
      )

    pid =
      start_supervised!(
        Supervisor.child_spec(
          {Connection,
           {config,
            name: :"recv_conn_#{:erlang.phash2(instance_id)}",
            instance_id: instance_id,
            parent_pid: self()}},
          restart: :temporary
        )
      )

    ctx = %{pid: pid, conn: Amarula.Conn.new(config), supervisor: sup, config: config}

    # These tests exercise the receive path; the tctoken issuance a 1:1 send fires
    # is noise here. Suppress it so no stray `privacy` IQ lands mid-assertion.
    suppress_tctoken_issuance(ctx)

    {:ok, Map.to_list(ctx)}
  end

  # --- shared wire helpers (send_flow_test style) ---

  defp inject(ctx, node), do: send(ctx.pid, {:inject_node, node})

  defp recv_frame do
    receive do
      {:frame_out, node} -> node
    after
      1000 -> flunk("timed out waiting for an outbound frame")
    end
  end

  # Outbound IQs use keyword-list attrs; injected replies use maps. Read either.
  defp attr(%Node{attrs: attrs}, key) when is_list(attrs) do
    case List.keyfind(attrs, key, 0) do
      {^key, value} -> value
      nil -> nil
    end
  end

  defp attr(node, key), do: NodeUtils.get_attr(node, key)

  # A first-ever 1:1 send fires a fire-and-forget tctoken issuance IQ
  # (xmlns="privacy") shortly after the message frame — irrelevant to these
  # receive-path flows, and racing it with a timed drain is how a suite acquires
  # a slow-CI flake. Suppress it instead: `should_issue_new?/2` skips issuance
  # when we already issued in the current bucket, so seeding `sender_timestamp`
  # means no IQ is ever emitted and there is nothing to drain.
  defp suppress_tctoken_issuance(ctx) do
    :ok =
      Amarula.Storage.put(ctx.conn.storage, ctx.config.profile, :tctoken, @jid, %{
        sender_timestamp: System.system_time(:second)
      })
  end

  defp with_id(%Node{attrs: attrs} = node, id), do: %{node | attrs: Map.put(attrs, "id", id)}

  defp attach_telemetry(events) do
    ref = :telemetry_test.attach_event_handlers(self(), events)
    on_exit(fn -> :telemetry.detach(ref) end)
    ref
  end

  # --- send-pipe helpers, to prime the retry cache with a real send ---

  defp usync_user_node(jid, device_ids) do
    devices =
      Node.create("device-list", %{}, Enum.map(device_ids, &device_node/1))

    Node.create("user", %{"jid" => jid}, [Node.create("devices", %{}, [devices])])
  end

  defp device_node("0"), do: Node.create("device", %{"id" => "0"}, nil)
  defp device_node(id), do: Node.create("device", %{"id" => id, "key-index" => "1"}, nil)

  # Our own user gets a companion device (1) besides the sending device (0) —
  # without one the own-user cache entry stays empty and every send re-USyncs,
  # which would make the cache-invalidation assertions vacuous.
  defp usync_reply(id, jids) do
    users =
      Enum.map(jids, fn
        @me_jid -> usync_user_node(@me_jid, ["0", "1"])
        jid -> usync_user_node(jid, ["0"])
      end)

    usync = Node.create("usync", %{}, [Node.create("list", %{}, users)])
    with_id(Node.create("iq", %{"type" => "result"}, [usync]), id)
  end

  defp bundle_reply(id, jids) do
    users = Enum.map(jids, &bundle_user_node/1)
    with_id(Node.create("iq", %{"type" => "result"}, [Node.create("list", %{}, users)]), id)
  end

  defp bundle_user_node(jid) do
    bundle = @bundle_path |> File.read!() |> JSON.decode!()

    Node.create("user", %{"jid" => jid}, [
      Node.create("registration", %{}, <<bundle["registrationId"]::big-unsigned-32>>),
      Node.create("identity", %{}, raw(d64(bundle["identityPub"]))),
      Node.create("skey", %{}, [
        Node.create("id", %{}, <<bundle["signedPreKeyId"]::big-unsigned-24>>),
        Node.create("value", %{}, raw(d64(bundle["signedPreKeyPub"]))),
        Node.create("signature", %{}, d64(bundle["signedPreKeySig"]))
      ]),
      Node.create("key", %{}, [
        Node.create("id", %{}, <<bundle["preKeyId"]::big-unsigned-24>>),
        Node.create("value", %{}, raw(d64(bundle["preKeyPub"])))
      ])
    ])
  end

  # The user jids a USync frame is querying.
  defp usync_queried(iq) do
    iq
    |> NodeUtils.get_binary_node_child("usync")
    |> NodeUtils.get_binary_node_child("list")
    |> Map.get(:content)
    |> Enum.map(&NodeUtils.get_attr(&1, "jid"))
  end

  # Drain outbound frames answering every send-pipe IQ (USync devices, encrypt
  # bundle fetch) until the relayed <message> appears; skips non-iq frames (acks).
  defp drain_to_message(ctx) do
    case recv_frame() do
      %{tag: "message"} = message ->
        message

      %{tag: "iq"} = iq ->
        case attr(iq, "xmlns") do
          "usync" ->
            inject(ctx, usync_reply(attr(iq, "id"), usync_queried(iq)))

          "encrypt" ->
            requested =
              iq
              |> NodeUtils.get_binary_node_child("key")
              |> Map.get(:content)
              |> Enum.map(&NodeUtils.get_attr(&1, "jid"))

            inject(ctx, bundle_reply(attr(iq, "id"), requested))

          _other ->
            # e.g. the fire-and-forget tctoken issuance IQ (xmlns="privacy") a
            # first-ever 1:1 send fires in the background — irrelevant to these
            # flows, so just drop it (no reply expected/awaited by the sender).
            :ok
        end

        drain_to_message(ctx)

      _other ->
        drain_to_message(ctx)
    end
  end

  # Run one full text send so the retry cache holds the message. Returns msg_id.
  defp complete_send(ctx, text) do
    task = Task.async(fn -> Connection.send_text(ctx.pid, @jid, text) end)
    message = drain_to_message(ctx)
    msg_id = message.attrs["id"]
    inject(ctx, Node.create("ack", %{"class" => "message", "id" => msg_id}, nil))
    assert {:ok, ^msg_id} = Task.await(task, 2000)
    msg_id
  end

  # --- retry/resend machinery (recipient couldn't decrypt OUR message) ---

  describe "inbound retry receipt (recipient asks us to resend)" do
    test "resends the cached message with the same id and acks the receipt", ctx do
      ref = attach_telemetry([[:amarula, :retry, :received]])
      msg_id = complete_send(ctx, "resend me")

      inject(ctx, retry_receipt(msg_id, @jid))

      # The receipt is acked first (class must echo the received node's tag).
      ack = recv_frame()
      assert ack.tag == "ack"
      assert attr(ack, "class") == "receipt"
      assert attr(ack, "id") == msg_id
      assert attr(ack, "to") == @jid

      # Then the original message is re-encrypted + resent with the SAME id, so
      # the recipient replaces rather than duplicates.
      resent = drain_to_message(ctx)
      assert resent.attrs["id"] == msg_id
      assert resent.attrs["to"] == @jid

      # A fire-and-forget retry resend (`from == nil`) must NOT leave a dangling
      # entry in `sender_monitors` once the previous tracked send has already
      # resolved — otherwise the sender's later `:normal` idle-stop would race a
      # fresh tracked send and strip its monitor.
      assert :sys.get_state(ctx.pid).sender_monitors == %{}

      assert_receive {[:amarula, :retry, :received], ^ref, %{count: 1}, _meta}
    end

    test "retry budgets and expiry are independent for two devices (#113)", ctx do
      id = complete_send(ctx, "two devices")
      other = "10000000001:2@s.whatsapp.net"
      [primary] = DeviceListCache.get(ctx.conn, @jid)
      :ok = DeviceListCache.put(ctx.conn, @jid, [primary, %{primary | jid: other, device: 2}])

      for _ <- 1..5 do
        inject(ctx, retry_receipt(id, @jid))
        assert recv_frame().tag == "ack"
        assert drain_to_message(ctx).attrs["to"] == @jid
      end

      inject(ctx, retry_receipt(id, @jid))
      assert recv_frame().tag == "ack"
      refute_receive {:frame_out, _}, 100

      inject(ctx, retry_receipt(id, other))
      assert recv_frame().tag == "ack"
      resent = drain_to_message(ctx)
      assert %{"to" => ^other, "device_fanout" => "false"} = resent.attrs
      refute Map.has_key?(resent.attrs, "recipient")
      refute NodeUtils.get_binary_node_child(resent, "participants")
      assert NodeUtils.get_binary_node_child(resent, "device-identity")

      first = {:send, id, "10000000001.0"}
      second = {:send, id, "10000000001.2"}
      assert %{^first => 5, ^second => 1} = :sys.get_state(ctx.pid).msg_retry_counts
      send(ctx.pid, {:forget_send_retry, first})
      assert :sys.get_state(ctx.pid).msg_retry_counts == %{second => 1}
    end

    test "PN and LID retries share a device budget and preserve the receipt route", ctx do
      lid = "10000000004@lid"
      LidMappingFileStore.store_mappings(ctx.conn, [{lid, @jid}])
      id = complete_send(ctx, "aliases")

      for jid <- [@jid, lid] do
        inject(ctx, retry_receipt(id, jid))
        assert recv_frame().tag == "ack"
        assert drain_to_message(ctx).attrs["to"] == jid
      end

      assert :sys.get_state(ctx.pid).msg_retry_counts == %{{:send, id, "10000000004_1.0"} => 2}

      own = retry_receipt(id, "10000000002:1@s.whatsapp.net")
      inject(ctx, put_in(own.attrs["recipient"], lid))
      assert recv_frame().tag == "ack"
      assert drain_to_message(ctx).attrs["recipient"] == lid
    end

    test "unrelated accounts and mismatched recipients cannot trigger a resend", ctx do
      id = complete_send(ctx, "private")
      stranger = "999@s.whatsapp.net"
      own = retry_receipt(id, "10000000002:1@s.whatsapp.net")

      for receipt <- [retry_receipt(id, stranger), put_in(own.attrs["recipient"], stranger)] do
        inject(ctx, receipt)
        assert recv_frame().tag == "ack"
      end

      assert :sys.get_state(ctx.pid).msg_retry_counts == %{}
      refute_receive {:frame_out, _}, 100
    end

    test "an unknown contact device cannot refresh a session or trigger fan-out", ctx do
      id = complete_send(ctx, "unknown")
      inject(ctx, retry_receipt(id, "10000000001:9@s.whatsapp.net", 2))
      assert recv_frame().tag == "ack"
      refute_receive {:frame_out, _}, 150
    end

    test "a retry for an id not in the cache acks but resends nothing", ctx do
      inject(ctx, retry_receipt("3EB0DOESNOTEXIST", @jid))

      ack = recv_frame()
      assert ack.tag == "ack"
      assert attr(ack, "id") == "3EB0DOESNOTEXIST"

      assert :sys.get_state(ctx.pid).msg_retry_counts == %{}

      # No cached copy and no get_message callback → nothing goes out.
      refute_receive {:frame_out, _}, 150
      assert Process.alive?(ctx.pid)
    end

    test "a retried MEDIA resend re-derives mediatype onto every enc (479 fix)", ctx do
      # ConversationSender derives type/mediatype from the message on every relay,
      # so a retried media send keeps the shape the server accepts (not ack 479).
      task =
        Task.async(fn ->
          Connection.send_message(ctx.pid, @jid, %Proto.Message{
            imageMessage: %Proto.Message.ImageMessage{url: "https://x/y", mimetype: "image/jpeg"}
          })
        end)

      sent = drain_to_message(ctx)
      msg_id = sent.attrs["id"]
      assert sent.attrs["type"] == "media"
      participants = NodeUtils.get_binary_node_child(sent, "participants")
      assert participants.content != []

      for device <- participants.content do
        assert NodeUtils.get_binary_node_child(device, "enc").attrs["mediatype"] == "image"
      end

      inject(ctx, Node.create("ack", %{"class" => "message", "id" => msg_id}, nil))
      assert {:ok, ^msg_id} = Task.await(task, 2000)

      inject(ctx, retry_receipt(msg_id, @jid))

      ack = recv_frame()
      assert ack.tag == "ack"

      resent = drain_to_message(ctx)
      assert resent.attrs["id"] == msg_id
      assert resent.attrs["type"] == "media"

      assert %{"to" => @jid, "device_fanout" => "false"} = resent.attrs
      refute NodeUtils.get_binary_node_child(resent, "participants")

      assert %Node{attrs: %{"mediatype" => "image", "count" => "1"}} =
               NodeUtils.get_binary_node_child(resent, "enc")
    end

    test "a retried poll keeps type=poll and its <meta polltype>", ctx do
      {poll, _secret} = MessageEncoder.poll("Lunch?", ["Yes", "No"], [])
      task = Task.async(fn -> Connection.send_message(ctx.pid, @jid, poll) end)

      sent = drain_to_message(ctx)
      msg_id = sent.attrs["id"]
      inject(ctx, Node.create("ack", %{"class" => "message", "id" => msg_id}, nil))
      assert {:ok, ^msg_id} = Task.await(task, 2000)

      inject(ctx, retry_receipt(msg_id, @jid))
      assert recv_frame().tag == "ack"

      resent = drain_to_message(ctx)
      assert resent.attrs["id"] == msg_id
      assert resent.attrs["type"] == "poll"

      assert %Node{attrs: %{"polltype" => "creation"}} =
               NodeUtils.get_binary_node_child(resent, "meta")
    end

    test "a retry receipt without an id is acked and otherwise ignored", ctx do
      node =
        Node.create("receipt", %{"from" => @jid, "type" => "retry"}, [
          Node.create("retry", %{"count" => "1", "v" => "1"}, nil)
        ])

      inject(ctx, node)

      ack = recv_frame()
      assert ack.tag == "ack"
      refute_receive {:frame_out, _}, 150
      assert Process.alive?(ctx.pid)
    end

    test "a retry receipt carrying <registration> and <keys> injects a fresh session and resends",
         ctx do
      msg_id = complete_send(ctx, "rebuild session")
      bundle = @bundle_path |> File.read!() |> JSON.decode!()

      # Corrupt/wipe the stored session so the resend can only succeed if the
      # retry receipt's inline <keys> bundle was injected.
      :ok = Amarula.Storage.delete(ctx.conn.storage, ctx.conn.profile, :session, "10000000001.0")

      node =
        Node.create("receipt", %{"from" => @jid, "id" => msg_id, "type" => "retry", "t" => "2"}, [
          Node.create("retry", %{"count" => "2", "id" => msg_id, "v" => "1"}, nil),
          Node.create("registration", %{}, <<bundle["registrationId"]::big-unsigned-32>>),
          Node.create("keys", %{}, [
            Node.create("type", %{}, <<5>>),
            Node.create("identity", %{}, raw(d64(bundle["identityPub"]))),
            Node.create("skey", %{}, [
              Node.create("id", %{}, <<bundle["signedPreKeyId"]::big-unsigned-24>>),
              Node.create("value", %{}, raw(d64(bundle["signedPreKeyPub"]))),
              Node.create("signature", %{}, d64(bundle["signedPreKeySig"]))
            ]),
            Node.create("key", %{}, [
              Node.create("id", %{}, <<bundle["preKeyId"]::big-unsigned-24>>),
              Node.create("value", %{}, raw(d64(bundle["preKeyPub"])))
            ])
          ])
        ])

      inject(ctx, node)

      ack = recv_frame()
      assert ack.tag == "ack"
      assert attr(ack, "class") == "receipt"

      # The resend goes out directly with the injected session (no encrypt IQ needed
      # for the recipient device).
      resent = drain_to_message(ctx)
      assert resent.attrs["id"] == msg_id
      assert SessionStore.load_session(ctx.conn, "10000000001.0") != nil
    end

    test "a late retry without a cached message leaves the current session untouched", ctx do
      complete_send(ctx, "newer conversation")
      before = SessionStore.load_session(ctx.conn, "10000000001.0")
      assert before
      node = retry_receipt("NOT_IN_CACHE", @jid)
      inject(ctx, %{node | content: [Node.create("retry", %{"count" => "2"}, nil)]})
      assert recv_frame().tag == "ack"
      :sys.get_state(ctx.pid)
      assert SessionStore.load_session(ctx.conn, "10000000001.0") == before
      refute_receive {:frame_out, _}, 100
    end

    test "a contact phone receives the unwrapped message and the receipt count", ctx do
      id = complete_send(ctx, "contact")
      {phone, keys} = Amarula.Connection.Receive.retry_keys_node(creds([]))
      registration = Node.create("registration", %{}, <<phone.registration_id::32>>)
      receipt = retry_receipt(id, @jid, 3)
      inject(ctx, %{receipt | content: receipt.content ++ [registration, keys]})
      assert recv_frame().tag == "ack"
      resent = recv_frame()
      assert %{"to" => @jid, "device_fanout" => "false"} = resent.attrs
      refute NodeUtils.get_binary_node_child(resent, "participants")

      assert %Node{attrs: %{"count" => "3", "type" => "pkmsg"}, content: body} =
               NodeUtils.get_binary_node_child(resent, "enc")

      decoded = decrypt_retry(body, phone)
      assert decoded.conversation == "contact"
      refute decoded.deviceSentMessage
    end

    test "a phone retry targets only the primary LID and keeps the customer's session untouched",
         ctx do
      alias Amarula.Protocol.Signal.SessionCipher
      lid = "10000000003@lid"

      :sys.replace_state(ctx.pid, fn state ->
        put_in(state.auth_creds.me, %{
          id: "10000000002:7@s.whatsapp.net",
          lid: "10000000003:7@lid"
        })
      end)

      id = complete_send(ctx, "phone copy")
      peer = SessionStore.load_session(ctx.conn, "10000000001.0")
      assert peer
      {phone, keys} = Amarula.Connection.Receive.retry_keys_node(creds([]))
      registration = Node.create("registration", %{}, <<phone.registration_id::32>>)
      receipt = retry_receipt(id, lid)
      inject(ctx, %{receipt | content: receipt.content ++ [registration, keys]})
      assert recv_frame().tag == "ack"
      resent = drain_to_message(ctx)

      assert %{"to" => ^lid, "id" => ^id, "device_fanout" => "false", "recipient" => @jid} =
               resent.attrs

      refute NodeUtils.get_binary_node_child(resent, "participants")

      assert %Node{attrs: %{"count" => "1", "type" => "pkmsg"}, content: body} =
               NodeUtils.get_binary_node_child(resent, "enc")

      decoded = decrypt_retry(body, phone)
      assert decoded.deviceSentMessage.destinationJid == @jid
      assert decoded.deviceSentMessage.message.conversation == "phone copy"
      assert SessionStore.load_session(ctx.conn, "10000000001.0") == peer

      # A later valid inline bundle must still refresh the same message.
      {new_phone, new_keys} = Amarula.Connection.Receive.retry_keys_node(creds([]))
      reg = Node.create("registration", %{}, <<new_phone.registration_id::32>>)
      inject(ctx, %{receipt | content: receipt.content ++ [reg, new_keys]})
      assert recv_frame().tag == "ack"
      retry_body = NodeUtils.get_binary_node_child(drain_to_message(ctx), "enc").content

      assert {:ok, _, _, _} =
               SessionCipher.decrypt_pre_key_whisper_message(
                 nil,
                 retry_body,
                 SessionStore.build(new_phone)
               )
    end

    test "a retry of an edit keeps the edit metadata and suppresses fan-out", ctx do
      key = %Proto.MessageKey{remoteJid: @jid, fromMe: true, id: "original"}
      edit = MessageEncoder.edit(key, "updated")
      task = Task.async(fn -> Connection.send_message(ctx.pid, @jid, edit) end)
      id = drain_to_message(ctx).attrs["id"]
      inject(ctx, Node.create("ack", %{"class" => "message", "id" => id}, nil))
      assert {:ok, ^id} = Task.await(task, 2000)

      device = "10000000002:1@s.whatsapp.net"
      inject(ctx, retry_receipt(id, device))
      assert recv_frame().tag == "ack"
      resent = drain_to_message(ctx)

      assert %{
               "id" => ^id,
               "edit" => "1",
               "to" => ^device,
               "recipient" => @jid,
               "device_fanout" => "false"
             } = resent.attrs

      assert %Node{attrs: %{"count" => "1", "decrypt-fail" => "hide"}} =
               NodeUtils.get_binary_node_child(resent, "enc")

      refute NodeUtils.get_binary_node_child(resent, "participants")
    end

    for kind <- [:send, :edit] do
      test "group #{kind} retry delivers the body and sender key only to the requesting phone",
           ctx do
        alias Amarula.Protocol.Signal.Group.{SenderKeyName, SenderKeyStore}
        group = "120363000000000001@g.us"
        lid = "10000000003@lid"
        me = %{id: "10000000002:7@s.whatsapp.net", lid: "10000000003:7@lid"}
        :sys.replace_state(ctx.pid, fn state -> put_in(state.auth_creds.me, me) end)
        key = %Proto.MessageKey{remoteJid: group, fromMe: true, id: "original"}

        body =
          %{send: MessageEncoder.text("reply"), edit: MessageEncoder.edit(key, "updated")}[
            unquote(kind)
          ]

        task = Task.async(fn -> Connection.send_message(ctx.pid, group, body) end)
        answer_group_query(ctx, group, lid)
        original = drain_to_message(ctx)
        id = original.attrs["id"]
        assert NodeUtils.get_binary_node_child(original, "enc").attrs["type"] == "skmsg"
        inject(ctx, Node.create("ack", %{"class" => "message", "id" => id}, nil))
        assert {:ok, ^id} = Task.await(task, 2000)

        name = SenderKeyName.from_jids(group, me.lid)
        assert {:ok, chain} = SenderKeyStore.load_sender_key(ctx.conn, name)
        peer = SessionStore.load_session(ctx.conn, "10000000004_1.0")
        assert peer
        {phone, keys} = Amarula.Connection.Receive.retry_keys_node(creds([]))
        registration = Node.create("registration", %{}, <<phone.registration_id::32>>)
        receipt = retry_receipt(id, group)
        attrs = Map.put(receipt.attrs, "participant", lid)
        request = %{receipt | attrs: attrs, content: receipt.content ++ [registration, keys]}

        inject(ctx, put_in(request.attrs["from"], "987@g.us"))
        assert recv_frame().tag == "ack"
        refute_receive {:frame_out, _}, 100

        # Exercise a real idle shutdown before the receipt arrives.
        iid = :sys.get_state(ctx.pid).instance_id

        {:ok, worker} =
          Amarula.Protocol.Signal.SessionCustodian.for_address(iid, ctx.conn, "10000000003_1.0")

        ref = Process.monitor(worker)
        send(worker, :timeout)
        assert_receive {:DOWN, ^ref, :process, ^worker, :normal}

        inject(ctx, request)
        assert recv_frame().tag == "ack"
        answer_group_query(ctx, group, lid)
        retry = drain_to_message(ctx)
        assert %{"id" => ^id, "to" => ^group, "participant" => ^lid} = retry.attrs
        assert retry.attrs["edit"] == original.attrs["edit"]
        refute NodeUtils.get_binary_node_child(retry, "participants")

        assert %Node{attrs: %{"type" => "pkmsg", "count" => "1"}, content: encrypted} =
                 NodeUtils.get_binary_node_child(retry, "enc")

        decoded = decrypt_retry(encrypted, phone)
        assert decoded.senderKeyDistributionMessage.groupId == group

        assert byte_size(decoded.senderKeyDistributionMessage.axolotlSenderKeyDistributionMessage) >
                 0

        assert %{decoded | senderKeyDistributionMessage: nil} == body
        assert SenderKeyStore.load_sender_key(ctx.conn, name) == {:ok, chain}
        assert SessionStore.load_session(ctx.conn, "10000000004_1.0") == peer

        # The same targeted shape applies to a different group member.
        contact = "10000000004@lid"
        inject(ctx, put_in(receipt.attrs["participant"], contact))
        assert recv_frame().tag == "ack"
        answer_group_query(ctx, group, lid)
        external = drain_to_message(ctx)
        assert %{"to" => ^group, "participant" => ^contact} = external.attrs
        refute NodeUtils.get_binary_node_child(external, "participants")
        assert NodeUtils.get_binary_node_child(external, "enc").attrs["type"] in ["pkmsg", "msg"]
        assert SenderKeyStore.load_sender_key(ctx.conn, name) == {:ok, chain}
      end
    end

    for scenario <- [:busy_session, :custodian_restart] do
      test "a cached retry can refresh after #{scenario}", ctx do
        id = complete_send(ctx, "original")

        case unquote(scenario) do
          :busy_session ->
            for _ <- 1..64, do: complete_send(ctx, "later")

          :custodian_restart ->
            iid = :sys.get_state(ctx.pid).instance_id

            {:ok, pid} =
              Amarula.Protocol.Signal.SessionCustodian.for_address(iid, ctx.conn, "10000000001.0")

            GenServer.stop(pid)
        end

        receipt = retry_receipt(id, @jid)
        inject(ctx, %{receipt | content: [Node.create("retry", %{"count" => "2"}, nil)]})
        assert recv_frame().tag == "ack"
        iq = recv_frame()
        assert iq.tag == "iq"
        assert attr(iq, "xmlns") == "encrypt"
        inject(ctx, bundle_reply(attr(iq, "id"), [@jid]))
        assert drain_to_message(ctx).attrs["id"] == id
      end
    end

    test "a replacement during a bundle fetch wins over the late response", ctx do
      id = complete_send(ctx, "before refresh")
      receipt = retry_receipt(id, @jid)
      inject(ctx, %{receipt | content: [Node.create("retry", %{"count" => "2"}, nil)]})
      assert recv_frame().tag == "ack"
      iq = recv_frame()
      assert attr(iq, "xmlns") == "encrypt"
      addr = "10000000001.0"
      state = :sys.get_state(ctx.pid)

      assert SessionInjector.inject(
               bundle_reply("new", [@jid]),
               state.auth_creds,
               ctx.conn,
               state.instance_id,
               :always
             ) == 1

      current = SessionStore.load_session(ctx.conn, addr)
      assert map_size(current.sessions) == 2
      inject(ctx, bundle_reply(attr(iq, "id"), [@jid]))
      assert drain_to_message(ctx).attrs["id"] == id
      after_retry = SessionStore.load_session(ctx.conn, addr)
      assert Map.keys(after_retry.sessions) == Map.keys(current.sessions)
    end

    test "a missing or malformed bundle leaves the previous session intact without replay", ctx do
      id = complete_send(ctx, "stale")
      previous = SessionStore.load_session(ctx.conn, "10000000001.0")
      bad = Node.create("user", %{"jid" => @jid}, [])

      for users <- [[], [bundle_user_node("999@s.whatsapp.net")], [bad]] do
        inject(ctx, retry_receipt(id, @jid, 2))
        assert recv_frame().tag == "ack"
        iq = recv_frame()
        assert attr(iq, "xmlns") == "encrypt"

        inject(
          ctx,
          Node.create("iq", %{"type" => "result", "id" => attr(iq, "id")}, [
            Node.create("list", %{}, users)
          ])
        )

        refute_receive {:frame_out, _}, 100
        assert SessionStore.load_session(ctx.conn, "10000000001.0") == previous
        refute SessionStore.load_session(ctx.conn, "999.0")
      end
    end

    test "a count>=2 retry receipt without <keys> fetches a fresh bundle on resend (whatsmeow #1302 / #1307)",
         ctx do
      msg_id = complete_send(ctx, "hosted retry without keys")
      assert SessionStore.load_session(ctx.conn, "10000000001.0") != nil

      node =
        Node.create("receipt", %{"from" => @jid, "id" => msg_id, "type" => "retry", "t" => "2"}, [
          Node.create("retry", %{"count" => "2", "id" => msg_id, "v" => "1"}, nil),
          Node.create("registration", %{}, <<1234::big-unsigned-32>>)
        ])

      inject(ctx, node)

      ack = recv_frame()
      assert ack.tag == "ack"
      assert attr(ack, "class") == "receipt"

      # The resend must issue an xmlns="encrypt"
      # prekey-bundle IQ for @jid before framing the resent <message>.
      encrypt_iq = recv_frame()
      assert encrypt_iq.tag == "iq"
      assert attr(encrypt_iq, "xmlns") == "encrypt"

      requested =
        encrypt_iq
        |> NodeUtils.get_binary_node_child("key")
        |> Map.get(:content)
        |> Enum.map(&NodeUtils.get_attr(&1, "jid"))

      assert requested == [@jid]
      inject(ctx, bundle_reply(attr(encrypt_iq, "id"), requested))

      resent = drain_to_message(ctx)
      assert resent.attrs["id"] == msg_id
      assert NodeUtils.get_binary_node_child(resent, "enc").attrs["count"] == "2"
      assert SessionStore.load_session(ctx.conn, "10000000001.0") != nil
    end
  end

  defp decrypt_retry(body, phone) do
    {:ok, padded, _, _} =
      Amarula.Protocol.Signal.SessionCipher.decrypt_pre_key_whisper_message(
        nil,
        body,
        SessionStore.build(phone)
      )

    Proto.Message.decode(binary_part(padded, 0, byte_size(padded) - :binary.last(padded)))
  end

  defp answer_group_query(ctx, group, lid) do
    iq = recv_frame()
    assert attr(iq, "xmlns") == "w:g2"

    members =
      for {user, pn} <- [{lid, @me_jid}, {"10000000004@lid", @jid}] do
        Node.create("participant", %{"jid" => user, "phone_number" => pn}, nil)
      end

    meta = Node.create("group", %{"id" => group, "addressing_mode" => "lid"}, members)
    inject(ctx, Node.create("iq", %{"type" => "result", "id" => attr(iq, "id")}, [meta]))
  end

  defp retry_receipt(msg_id, from, count \\ 1) do
    Node.create("receipt", %{"from" => from, "id" => msg_id, "type" => "retry", "t" => "1"}, [
      Node.create(
        "retry",
        %{"count" => Integer.to_string(count), "id" => msg_id, "v" => "1"},
        nil
      )
    ])
  end

  # --- retry request (WE couldn't decrypt an inbound message) ---

  describe "undecryptable inbound message" do
    test "sends a retry receipt (count=1, registration, no keys) then a 500 nack", ctx do
      ref = attach_telemetry([[:amarula, :retry, :sent]])

      inject(ctx, undecryptable_message("MSGFAIL1", @jid))

      receipt = recv_frame()
      assert receipt.tag == "receipt"
      assert attr(receipt, "type") == "retry"
      assert attr(receipt, "id") == "MSGFAIL1"
      assert attr(receipt, "to") == @jid

      retry = NodeUtils.get_binary_node_child(receipt, "retry")
      assert attr(retry, "count") == "1"
      assert attr(retry, "id") == "MSGFAIL1"

      registration = NodeUtils.get_binary_node_child(receipt, "registration")
      assert registration.content == <<ctx.config.auth.registration_id::big-unsigned-32>>

      # First retry carries NO keys bundle — that's the count>1 escalation.
      assert NodeUtils.get_binary_node_child(receipt, "keys") == nil

      nack = recv_frame()
      assert nack.tag == "ack"
      assert attr(nack, "class") == "message"
      assert attr(nack, "id") == "MSGFAIL1"
      assert attr(nack, "error") == "500"

      assert_receive {[:amarula, :retry, :sent], ^ref, %{count: 1, attempt: 1}, _meta}
    end

    test "a status post is delivered on the status channel and receipted to the feed", ctx do
      author = "5511777777777@s.whatsapp.net"

      inject(
        ctx,
        plaintext_message("STATUS1", "status@broadcast", %Proto.Message{conversation: "story"}, %{
          "participant" => author
        })
      )

      assert_receive {:amarula, :messages_upsert, %{messages: [msg]}}
      assert msg.channel == Amarula.Address.status()
      assert msg.from == Amarula.Address.parse(author)
      assert msg.content == "story"

      receipt = recv_frame()
      assert receipt.tag == "receipt"
      assert attr(receipt, "to") == "status@broadcast"
      assert attr(receipt, "participant") == author
      assert attr(receipt, "type") == nil
    end

    test "a status post in a top-level <status> stanza is delivered and acked class=status (whatsmeow 06b1c299bb)",
         ctx do
      author = "5511777777777@s.whatsapp.net"

      node =
        plaintext_message("STATUS3", "status@broadcast", %Proto.Message{conversation: "story"}, %{
          "participant" => author
        })

      inject(ctx, %{node | tag: "status"})

      assert_receive {:amarula, :messages_upsert, %{messages: [msg]}}
      assert msg.channel == Amarula.Address.status()
      assert msg.content == "story"

      receipt = recv_frame()
      assert receipt.tag == "receipt"
      assert attr(receipt, "to") == "status@broadcast"

      ack = recv_frame()
      assert ack.tag == "ack"
      assert attr(ack, "id") == "STATUS3"
      assert attr(ack, "class") == "status"
    end

    test "our own status post (from another device) gets a plain sender receipt", ctx do
      inject(
        ctx,
        plaintext_message("STATUS2", "status@broadcast", %Proto.Message{conversation: "mine"}, %{
          "participant" => @me_jid
        })
      )

      assert_receive {:amarula, :messages_upsert, %{messages: [msg]}}
      assert msg.from_me
      assert msg.channel == Amarula.Address.status()

      receipt = recv_frame()
      assert attr(receipt, "to") == "status@broadcast"
      assert attr(receipt, "participant") == @me_jid
      assert attr(receipt, "recipient") == nil
      assert attr(receipt, "type") == "sender"
    end

    test "a channel post arrives as a bare <plaintext>, is delivered, and is only acked", ctx do
      channel = "120363000000000000@newsletter"

      body =
        Node.create("plaintext", %{}, Proto.Message.encode(%Proto.Message{conversation: "news"}))

      inject(
        ctx,
        Node.create(
          "message",
          %{"from" => channel, "id" => "NL1", "t" => "1700000000", "server_id" => "118"},
          [body]
        )
      )

      assert_receive {:amarula, :messages_upsert, %{messages: [msg]}}
      assert msg.channel == Amarula.Address.newsletter(channel)
      assert msg.content == "news"
      assert msg.server_id == "118"

      # No delivery receipt for a channel post — only the stanza ack.
      ack = recv_frame()
      assert ack.tag == "ack"
      assert attr(ack, "id") == "NL1"
      assert attr(ack, "error") == nil
      refute_receive {:frame_out, _}, 150
    end

    test "an undecodable channel post is plain-acked, with no retry and no nack", ctx do
      channel = "120363000000000000@newsletter"
      bad = Node.create("plaintext", %{}, <<0xFF, 0xFF, 0xFF>>)

      inject(ctx, Node.create("message", %{"from" => channel, "id" => "NL2", "t" => "1"}, [bad]))

      ack = recv_frame()
      assert ack.tag == "ack"
      assert attr(ack, "id") == "NL2"
      assert attr(ack, "error") == nil
      refute_receive {:frame_out, _}, 150
      assert Process.alive?(ctx.pid)
    end

    test "our own broadcast-list send is delivered on the list, with a plain sender receipt",
         ctx do
      list = "1700000000@broadcast"

      inject(
        ctx,
        plaintext_message("BL1", list, %Proto.Message{conversation: "to all"}, %{
          "participant" => @me_jid
        })
      )

      assert_receive {:amarula, :messages_upsert, %{messages: [msg]}}
      assert msg.channel == Amarula.Address.parse(list)
      assert Amarula.Address.broadcast?(msg.channel)
      assert msg.from_me

      receipt = recv_frame()
      assert receipt.tag == "receipt"
      assert attr(receipt, "to") == list
      assert attr(receipt, "participant") == @me_jid
      assert attr(receipt, "recipient") == nil
      assert attr(receipt, "type") == "sender"
    end

    test "a Meta AI message is delivered on a :bot channel and receipted", ctx do
      bot = "13135550002@bot"
      inject(ctx, plaintext_message("BOT1", bot, %Proto.Message{conversation: "hello"}))

      assert_receive {:amarula, :messages_upsert, %{messages: [msg]}}
      assert Amarula.Address.bot?(msg.channel)
      assert msg.content == "hello"

      receipt = recv_frame()
      assert receipt.tag == "receipt"
      assert attr(receipt, "to") == bot
    end

    test "an undecryptable status is retried then plain-acked without a nack", ctx do
      ref = attach_telemetry([[:amarula, :decrypt, :exception], [:amarula, :retry, :sent]])
      inject(ctx, undecryptable_message("STATUSFAIL1", "status@broadcast"))

      receipt = recv_frame()
      assert receipt.tag == "receipt"
      assert attr(receipt, "id") == "STATUSFAIL1"
      assert attr(receipt, "to") == "status@broadcast"
      assert attr(receipt, "type") == "retry"

      ack = recv_frame()
      assert ack.tag == "ack"
      assert attr(ack, "id") == "STATUSFAIL1"
      assert attr(ack, "class") == "message"
      assert attr(ack, "error") == nil

      assert_receive {[:amarula, :decrypt, :exception], ^ref, %{count: 1},
                      %{reason: :nothing_decrypted}}

      assert_receive {[:amarula, :retry, :sent], ^ref, %{count: 1, attempt: 1}, _meta}

      refute_receive {:frame_out, _}, 150
      assert Process.alive?(ctx.pid)
    end

    test "an undecryptable from_me message is plain-acked without retry or 500 nack (Baileys #2864)",
         ctx do
      ref = attach_telemetry([[:amarula, :decrypt, :exception], [:amarula, :retry, :sent]])
      inject(ctx, undecryptable_message("OWNFAIL1", @me_jid))

      ack = recv_frame()
      assert ack.tag == "ack"
      assert attr(ack, "id") == "OWNFAIL1"
      assert attr(ack, "class") == "message"
      assert attr(ack, "error") == nil

      assert_receive {[:amarula, :decrypt, :exception], ^ref, %{count: 1},
                      %{reason: :nothing_decrypted}}

      refute_receive {[:amarula, :retry, :sent], ^ref, _, _}, 100
      refute_receive {:frame_out, _}, 150
      assert Process.alive?(ctx.pid)
    end

    test "a second failure from the same peer escalates: count=2 with a <keys> bundle", ctx do
      ref = attach_telemetry([[:amarula, :retry, :sent]])

      inject(ctx, undecryptable_message("MSGFAIL1", @jid))
      _receipt1 = recv_frame()
      _nack1 = recv_frame()

      inject(ctx, undecryptable_message("MSGFAIL2", @jid))
      receipt2 = recv_frame()
      assert receipt2.tag == "receipt"
      retry = NodeUtils.get_binary_node_child(receipt2, "retry")
      # The counter is keyed on the peer, not the message id — a NEW id from the
      # same broken sender still escalates.
      assert attr(retry, "count") == "2"
      assert attr(retry, "id") == "MSGFAIL2"

      # count>1 ⇒ a fresh session bundle so the sender can rebuild from scratch.
      keys = NodeUtils.get_binary_node_child(receipt2, "keys")
      assert %Node{} = keys
      child_tags = Enum.map(keys.content, & &1.tag)
      assert child_tags == ["type", "identity", "key", "skey", "device-identity"]

      # The one-time prekey in the bundle was reserved (persisted) — its id is a
      # real 3-byte id and the value a 32-byte pubkey.
      key = NodeUtils.get_binary_node_child(keys, "key")
      assert %Node{content: <<_id::big-unsigned-24>>} = NodeUtils.get_binary_node_child(key, "id")

      assert %Node{content: <<_pub::binary-size(32)>>} =
               NodeUtils.get_binary_node_child(key, "value")

      _nack2 = recv_frame()

      assert_receive {[:amarula, :retry, :sent], ^ref, %{attempt: 1}, _}
      assert_receive {[:amarula, :retry, :sent], ^ref, %{attempt: 2}, _}
    end
  end

  # A <message> whose <enc type="msg"> can't decrypt (no session with the peer).
  defp undecryptable_message(id, from) do
    enc = Node.create("enc", %{"type" => "msg", "v" => "2"}, <<1, 2, 3, 4>>)

    Node.create(
      "message",
      %{"from" => from, "id" => id, "t" => "1700000000", "type" => "text"},
      [enc]
    )
  end

  # --- PN→LID session migration (#15) ---

  describe "PN→LID session migration" do
    test "moves a PN sender's session onto the LID address before decrypting", ctx do
      conn = ctx.conn

      # We know this contact's PN and LID are the same account and hold a live
      # PN-keyed Signal session for them.
      SessionStore.store_session(conn, "10000000001.0", %{sessions: %{live: true}})
      LidMappingFileStore.store_mappings(conn, [{"20000000009@lid", @jid}])

      # An inbound message from the PN address drives handle_message; the retry
      # receipt it emits (undecryptable) is our barrier that migration has run.
      inject(ctx, undecryptable_message("MIG1", @jid))
      assert recv_frame().tag == "receipt"

      # The ratchet moved to the LID signal-address; the PN entry is gone.
      assert SessionStore.load_session(conn, "20000000009_1.0") == %{sessions: %{live: true}}
      assert SessionStore.load_session(conn, "10000000001.0") == nil
    end

    test "leaves a PN sender with no known LID untouched", ctx do
      conn = ctx.conn
      SessionStore.store_session(conn, "10000000001.0", %{sessions: %{live: true}})

      inject(ctx, undecryptable_message("MIG2", @jid))
      assert recv_frame().tag == "receipt"

      # No mapping → no migration; the session stays under the PN address.
      assert SessionStore.load_session(conn, "10000000001.0") == %{sessions: %{live: true}}
    end

    # Send-path handler (migrate_pn_sessions/2, a synchronous call). The invariant
    # the feature rests on: a contact whose PN session we could move must NOT be
    # force-refreshed (that would clobber the moved ratchet); only a contact with
    # nothing to move falls back to a fresh bundle fetch.
    test "send-path: a contact with a PN session is re-keyed, with no bundle fetch", ctx do
      conn = ctx.conn
      SessionStore.store_session(conn, "10000000001.0", %{sessions: %{live: true}})

      assert :ok = Connection.migrate_pn_sessions(ctx.pid, [{"20000000009@lid", @jid}])

      # Ratchet moved to the LID address; the PN entry is gone.
      assert SessionStore.load_session(conn, "20000000009_1.0") == %{sessions: %{live: true}}
      assert SessionStore.load_session(conn, "10000000001.0") == nil
      # :migrated → NO force-refresh IQ.
      refute_receive {:frame_out, _}, 100
    end

    test "send-path: a contact with no PN session triggers a bundle fetch", ctx do
      assert :ok = Connection.migrate_pn_sessions(ctx.pid, [{"20000000009@lid", @jid}])

      # :none → a force-refresh encrypt IQ goes out for the LID.
      iq = recv_frame()
      assert iq.tag == "iq"
      assert attr(iq, "xmlns") == "encrypt"
    end
  end

  # --- notification dispatch ---

  describe "notification dispatch" do
    test "server_sync: acks, then resyncs exactly the named app-state collection", ctx do
      node =
        Node.create("notification", %{"type" => "server_sync", "from" => @server, "id" => "N1"}, [
          Node.create("collection", %{"name" => "regular_high"}, nil)
        ])

      inject(ctx, node)

      ack = recv_frame()
      assert ack.tag == "ack"
      assert attr(ack, "class") == "notification"
      assert attr(ack, "type") == "server_sync"

      sync_iq = recv_frame()
      assert sync_iq.tag == "iq"
      assert attr(sync_iq, "xmlns") == "w:sync:app:state"
      assert attr(sync_iq, "type") == "set"

      sync = NodeUtils.get_binary_node_child(sync_iq, "sync")
      assert [collection] = sync.content
      assert attr(collection, "name") == "regular_high"
      assert attr(collection, "version") == "0"
      assert attr(collection, "return_snapshot") == "true"

      # The tracked reply continues in handle_tracked_iq(:app_state_sync) — an
      # empty result is applied without crashing or emitting spurious events.
      inject(ctx, with_id(Node.create("iq", %{"type" => "result"}, []), attr(sync_iq, "id")))
      refute_receive {:amarula, :chats_update, _}, 100
      assert Process.alive?(ctx.pid)
    end

    @tag config: %{sync_app_state: false}
    test "force_resync still sends its IQ with sync_app_state: false", ctx do
      # The flag suppresses the AUTOMATIC triggers; an explicit force_resync is the
      # consumer asking anyway. It resets local versions to 0 first, so honouring
      # the gate here would wipe them and send nothing.
      Amarula.AppState.force_resync(ctx.pid, ["regular_high"])

      iq = recv_frame()
      assert iq.tag == "iq"
      assert attr(iq, "xmlns") == "w:sync:app:state"
      assert Process.alive?(ctx.pid)
    end

    @tag config: %{sync_app_state: false}
    test "server_sync with sync_app_state: false acks but sends no resync IQ (#59)", ctx do
      node =
        Node.create(
          "notification",
          %{"type" => "server_sync", "from" => @server, "id" => "N1b"},
          [
            Node.create("collection", %{"name" => "regular_high"}, nil)
          ]
        )

      inject(ctx, node)

      # Still acked — we don't want the server to think the notification was lost.
      ack = recv_frame()
      assert ack.tag == "ack"
      assert attr(ack, "type") == "server_sync"

      # ...but no app-state resync IQ follows.
      refute_receive {:frame_out, %Node{tag: "iq"}}, 200
      assert Process.alive?(ctx.pid)
    end

    test "privacy_token: stores the peer's token under sender_lid, not from", ctx do
      lid = "20000000001@lid"
      token = "peer-trusted-contact-token"
      ts = System.system_time(:second)

      # This is the channel a peer's token for us actually arrives on — the
      # issuance IQ's own reply is commonly empty. The token node's `jid` attr
      # here is OUR device jid, so it must be ignored in favour of the sender
      # resolved from the notification (Baileys handlePrivacyTokenNotification).
      node =
        Node.create(
          "notification",
          %{"type" => "privacy_token", "from" => @jid, "sender_lid" => lid, "id" => "N-TC"},
          [
            Node.create("tokens", %{}, [
              Node.create(
                "token",
                %{
                  "jid" => @me_jid,
                  "t" => Integer.to_string(ts),
                  "type" => "trusted_contact"
                },
                token
              )
            ])
          ]
        )

      inject(ctx, node)

      ack = recv_frame()
      assert ack.tag == "ack"
      assert attr(ack, "type") == "privacy_token"

      # handle_notification/2 acks *before* dispatching, so the ack frame above
      # doesn't mean the token was stored yet. A sync call serializes behind the
      # notification's own handling.
      _ = :sys.get_state(ctx.pid)

      # Stored under the sender's LID — so a later 1:1 send to that contact
      # finds it. Keyed by `from` (or by our own jid) it would never be found.
      assert TcTokenStore.valid_token(ctx.conn, lid) == token
    end

    test "encrypt from the server with a low count: uploads fresh prekeys", ctx do
      node =
        Node.create("notification", %{"type" => "encrypt", "from" => @server, "id" => "N2"}, [
          Node.create("count", %{"value" => "7"}, nil)
        ])

      inject(ctx, node)

      _ack = recv_frame()

      upload = recv_frame()
      assert upload.tag == "iq"
      assert attr(upload, "xmlns") == "encrypt"
      assert attr(upload, "type") == "set"

      # The batch refills toward the initial pool (812 - 7), not a token top-up.
      list = NodeUtils.get_binary_node_child(upload, "list")
      assert length(list.content) == 805
      assert Enum.all?(list.content, &(&1.tag == "key"))
    end

    test "encrypt from the server with a healthy count: no upload", ctx do
      node =
        Node.create("notification", %{"type" => "encrypt", "from" => @server, "id" => "N3"}, [
          Node.create("count", %{"value" => "500"}, nil)
        ])

      inject(ctx, node)

      ack = recv_frame()
      assert ack.tag == "ack"
      refute_receive {:frame_out, _}, 150
    end

    test "encrypt from a peer (identity change) wipes the session, then force-refreshes", ctx do
      conn = ctx.conn
      SessionStore.store_session(conn, "10000000001.0", %{sessions: %{stale: true}})

      node =
        Node.create("notification", %{"type" => "encrypt", "from" => @jid, "id" => "N-ID"}, [
          Node.create("identity", %{}, <<1, 2, 3>>)
        ])

      inject(ctx, node)
      _ack = recv_frame()

      iq = recv_frame()
      assert iq.tag == "iq"
      assert attr(iq, "xmlns") == "encrypt"

      user =
        iq |> NodeUtils.get_binary_node_child("key") |> NodeUtils.get_binary_node_child("user")

      assert attr(user, "jid") == @jid

      # The stale session was wiped up front, before the refresh IQ went out.
      assert SessionStore.load_session(conn, "10000000001.0") == nil
    end

    test "encrypt from a peer we have no session with: no refresh", ctx do
      node =
        Node.create("notification", %{"type" => "encrypt", "from" => @jid, "id" => "N-ID2"}, [
          Node.create("identity", %{}, <<1, 2, 3>>)
        ])

      inject(ctx, node)

      ack = recv_frame()
      assert ack.tag == "ack"
      refute_receive {:frame_out, _}, 150
    end

    test "devices: drops the cached device list so the next send re-USyncs", ctx do
      # Prime the device cache (the first send USyncs both users).
      _msg_id = complete_send(ctx, "prime the cache")

      # Sanity: a second send is a pure cache hit — the first frame is <message>.
      task = Task.async(fn -> Connection.send_text(ctx.pid, @jid, "cache hit") end)
      cached = recv_frame()
      assert cached.tag == "message"
      inject(ctx, Node.create("ack", %{"class" => "message", "id" => cached.attrs["id"]}, nil))
      assert {:ok, _} = Task.await(task, 2000)

      # A devices notification for the recipient invalidates their cached list.
      node =
        Node.create("notification", %{"type" => "devices", "from" => @jid, "id" => "N4"}, [
          Node.create("add", %{}, [Node.create("device", %{"jid" => @jid}, nil)])
        ])

      inject(ctx, node)
      _ack = recv_frame()

      # The next send must re-fetch devices: the first frame is a USync IQ again.
      _task = Task.async(fn -> Connection.send_text(ctx.pid, @jid, "after invalidate") end)
      frame = recv_frame()
      assert frame.tag == "iq"
      assert attr(frame, "xmlns") == "usync"
      assert @jid in usync_queried(frame)
    end

    test "w:gp2: emits a :group_update event with the parsed change", ctx do
      group = "120363000000000042@g.us"

      node =
        Node.create(
          "notification",
          %{"type" => "w:gp2", "from" => group, "participant" => @jid, "id" => "N5"},
          [Node.create("add", %{}, [Node.create("participant", %{"jid" => @jid}, nil)])]
        )

      inject(ctx, node)

      _ack = recv_frame()

      assert_receive {:amarula, :group_update, update}
      assert %Amarula.Address{kind: :group} = update.group
      assert update.group.user == "120363000000000042"

      assert {:participants, :add, [%{address: %Amarula.Address{user: "10000000001"}}]} =
               update.action
    end

    test "w:gp2: emits :group_update for every child and learns LID↔PN mappings (whatsmeow #1278)",
         ctx do
      group = "120363000000000042@g.us"
      new_pn = "10000000099@s.whatsapp.net"
      new_lid = "20000000099@lid"

      node =
        Node.create(
          "notification",
          %{
            "type" => "w:gp2",
            "from" => group,
            "participant" => "20000000001@lid",
            "participant_pn" => @jid,
            "id" => "N5b"
          },
          [
            Node.create("remove", %{}, [
              Node.create("participant", %{"jid" => "20000000001@lid"}, nil)
            ]),
            Node.create("add", %{}, [
              Node.create(
                "participant",
                %{"jid" => new_lid, "phone_number" => new_pn},
                nil
              )
            ])
          ]
        )

      inject(ctx, node)
      _ack = recv_frame()

      assert_receive {:amarula, :lid_mapping_update, mappings}
      assert length(mappings) == 2

      assert_receive {:amarula, :group_update,
                      %{action: {:participants, :remove, [%{address: %{user: "20000000001"}}]}}}

      assert_receive {:amarula, :group_update,
                      %{action: {:participants, :add, [%{address: %{user: "20000000099"}}]}}}

      assert LidMappingFileStore.lid_for_pn(ctx.conn, @jid) == "20000000001"
      assert LidMappingFileStore.lid_for_pn(ctx.conn, new_pn) == "20000000099"
    end

    test "picture: emits a :contacts_update with img_url changed/removed", ctx do
      changed =
        Node.create("notification", %{"type" => "picture", "from" => @jid, "id" => "N6"}, [
          Node.create("set", %{}, nil)
        ])

      inject(ctx, changed)
      _ack = recv_frame()
      assert_receive {:amarula, :contacts_update, [%{id: id, img_url: "changed"}]}
      assert id == @jid

      removed =
        Node.create("notification", %{"type" => "picture", "from" => @jid, "id" => "N7"}, [])

      inject(ctx, removed)
      _ack = recv_frame()
      assert_receive {:amarula, :contacts_update, [%{img_url: "removed"}]}
    end

    test "account_sync blocklist: emits :blocklist_update items", ctx do
      node =
        Node.create(
          "notification",
          %{"type" => "account_sync", "from" => @server, "id" => "N8"},
          [
            Node.create("blocklist", %{}, [
              Node.create("item", %{"jid" => @jid, "action" => "block"}, nil)
            ])
          ]
        )

      inject(ctx, node)
      _ack = recv_frame()

      assert_receive {:amarula, :blocklist_update, [%{jid: jid, action: "block"}]}
      assert jid == @jid
    end

    test "account_sync disappearing_mode: persists the duration into creds", ctx do
      node =
        Node.create(
          "notification",
          %{"type" => "account_sync", "from" => @server, "id" => "N9"},
          [
            Node.create("disappearing_mode", %{"duration" => "604800"}, nil)
          ]
        )

      inject(ctx, node)
      _ack = recv_frame()

      creds = Connection.get_auth_creds(ctx.pid)
      assert creds.account_settings.default_disappearing_mode == "604800"
    end

    test "an unknown notification type is acked and dropped without crashing", ctx do
      node =
        Node.create("notification", %{"type" => "mystery", "from" => @server, "id" => "N10"}, [])

      inject(ctx, node)

      ack = recv_frame()
      assert ack.tag == "ack"
      assert attr(ack, "type") == "mystery"
      refute_receive {:frame_out, _}, 100
      assert Process.alive?(ctx.pid)
    end
  end

  # --- tracked-IQ login bootstrap (auth success → prekey count → open) ---

  describe "login bootstrap (tracked IQs)" do
    test "auth success with an empty server pool: upload, then finish_login + :open", ctx do
      inject(ctx, Node.create("success", %{"lid" => "20000000002@lid"}, nil))

      # 1. The prekey-count query goes out.
      count_iq = recv_frame()
      assert count_iq.tag == "iq"
      assert attr(count_iq, "xmlns") == "encrypt"
      assert attr(count_iq, "type") == "get"
      assert %Node{} = NodeUtils.get_binary_node_child(count_iq, "count")

      # The success node's lid was adopted into creds.
      assert Connection.get_auth_creds(ctx.pid).me.lid == "20000000002@lid"

      # 2. Server holds 0 → a full upload IQ goes out.
      inject(ctx, count_reply(attr(count_iq, "id"), 0))
      upload = recv_frame()
      assert attr(upload, "xmlns") == "encrypt"
      assert attr(upload, "type") == "set"
      assert length(NodeUtils.get_binary_node_child(upload, "list").content) == 812

      # 3. Upload confirmed → finish_login: passive active, unified session,
      # digest, init queries, presence — and the :open connection update.
      inject(ctx, with_id(Node.create("iq", %{"type" => "result"}, []), attr(upload, "id")))

      passive = recv_frame()
      assert attr(passive, "xmlns") == "passive"
      assert %Node{} = NodeUtils.get_binary_node_child(passive, "active")

      assert_receive {:amarula, :connection_update, %{connection: :open}}
    end

    test "auth success with a healthy pool skips the upload and opens directly", ctx do
      inject(ctx, Node.create("success", %{}, nil))

      count_iq = recv_frame()
      inject(ctx, count_reply(attr(count_iq, "id"), 500))

      # No upload IQ: the very next frame is finish_login's passive active.
      passive = recv_frame()
      assert passive.tag == "iq"
      assert attr(passive, "xmlns") == "passive"

      assert_receive {:amarula, :connection_update, %{connection: :open}}
    end

    @tag config: %{fire_init_queries: false}
    test "fire_init_queries: false skips the post-login init queries (#59)", ctx do
      inject(ctx, Node.create("success", %{}, nil))
      count_iq = recv_frame()
      inject(ctx, count_reply(attr(count_iq, "id"), 500))

      # finish_login frame order: passive active, unified-session <ib>, digest,
      # [init queries], presence. With init queries OFF the frame right after the
      # digest IQ is the presence — never the props/blocklist/privacy IQs.
      assert attr(recv_frame(), "xmlns") == "passive"
      assert recv_frame().tag == "ib"
      assert recv_frame().tag == "iq"

      next = recv_frame()
      assert next.tag == "presence"

      assert_receive {:amarula, :connection_update, %{connection: :open}}
    end

    test "a failed prekey-count query still finishes login (:open is not blocked)", ctx do
      inject(ctx, Node.create("success", %{}, nil))

      count_iq = recv_frame()
      inject(ctx, with_id(Node.create("iq", %{"type" => "error"}, []), attr(count_iq, "id")))

      passive = recv_frame()
      assert attr(passive, "xmlns") == "passive"
      assert_receive {:amarula, :connection_update, %{connection: :open}}
    end

    test "a digest reply without <digest> triggers a one-shot prekey re-upload", ctx do
      inject(ctx, Node.create("success", %{}, nil))
      count_iq = recv_frame()
      inject(ctx, count_reply(attr(count_iq, "id"), 500))

      # finish_login frames: passive, unified session <ib>, then the digest IQ.
      _passive = recv_frame()
      ib = recv_frame()
      assert ib.tag == "ib"
      digest_iq = recv_frame()
      assert digest_iq.tag == "iq"
      assert %Node{} = NodeUtils.get_binary_node_child(digest_iq, "digest")

      # Drain the three init queries + presence that finish_login also sent.
      for _ <- 1..4, do: recv_frame()

      # Reply WITHOUT a <digest> child → the server didn't validate our bundle →
      # a min-count re-upload goes out (and must NOT loop back into finish_login).
      inject(ctx, with_id(Node.create("iq", %{"type" => "result"}, []), attr(digest_iq, "id")))

      reupload = recv_frame()
      assert attr(reupload, "xmlns") == "encrypt"
      assert attr(reupload, "type") == "set"
      assert length(NodeUtils.get_binary_node_child(reupload, "list").content) == 5

      # Confirming the re-upload ends the sequence — no second digest, no loop.
      inject(ctx, with_id(Node.create("iq", %{"type" => "result"}, []), attr(reupload, "id")))
      refute_receive {:frame_out, _}, 150
    end
  end

  defp count_reply(id, count) do
    with_id(
      Node.create("iq", %{"type" => "result"}, [
        Node.create("count", %{"value" => Integer.to_string(count)}, nil)
      ]),
      id
    )
  end

  # --- offline batch (<ib> preview/complete) ---

  describe "offline batch" do
    test "an offline_preview is answered with an offline_batch request", ctx do
      inject(
        ctx,
        Node.create("ib", %{}, [Node.create("offline_preview", %{"count" => "5"}, nil)])
      )

      reply = recv_frame()
      assert reply.tag == "ib"
      batch = NodeUtils.get_binary_node_child(reply, "offline_batch")
      assert attr(batch, "count") == "100"
    end

    test "offline complete emits received_pending_notifications", ctx do
      inject(ctx, Node.create("ib", %{}, [Node.create("offline", %{"count" => "5"}, nil)]))

      assert_receive {:amarula, :connection_update, %{received_pending_notifications: true}}
      # Purely informational — nothing goes out.
      refute_receive {:frame_out, _}, 100
    end
  end

  # --- dirty flag ---

  describe "ib dirty" do
    test "clears the dirty bits with a clean IQ echoing type + timestamp", ctx do
      inject(
        ctx,
        Node.create("ib", %{}, [
          Node.create("dirty", %{"type" => "groups", "timestamp" => "1700000001"}, nil)
        ])
      )

      clean_iq = recv_frame()
      assert clean_iq.tag == "iq"
      assert attr(clean_iq, "xmlns") == "urn:xmpp:whatsapp:dirty"
      clean = NodeUtils.get_binary_node_child(clean_iq, "clean")
      assert attr(clean, "type") == "groups"
      assert attr(clean, "timestamp") == "1700000001"

      # A non-account_sync dirty type does NOT trigger an app-state resync.
      refute_receive {:frame_out, %Node{tag: "iq"}}, 100
    end

    test "an account_sync dirty flag also resyncs app state", ctx do
      inject(
        ctx,
        Node.create("ib", %{}, [Node.create("dirty", %{"type" => "account_sync"}, nil)])
      )

      clean_iq = recv_frame()
      assert attr(clean_iq, "xmlns") == "urn:xmpp:whatsapp:dirty"

      sync_iq = recv_frame()
      assert attr(sync_iq, "xmlns") == "w:sync:app:state"
      sync = NodeUtils.get_binary_node_child(sync_iq, "sync")
      # The full resync asks for all five collections.
      assert length(sync.content) == 5
    end
  end

  # --- presence / chatstate ---

  describe "inbound presence" do
    test "a <presence unavailable> emits :presence_update with last_seen", ctx do
      inject(
        ctx,
        Node.create("presence", %{"from" => @jid, "type" => "unavailable", "last" => "1700"}, nil)
      )

      assert_receive {:amarula, :presence_update, update}
      assert update.presence == :unavailable
      assert update.last_seen == 1700
      assert %Amarula.Address{user: "10000000001"} = update.jid
      # Unsolicited: no ack goes out for presence.
      refute_receive {:frame_out, _}, 100
    end

    test "a <chatstate composing> emits :presence_update :composing", ctx do
      inject(
        ctx,
        Node.create("chatstate", %{"from" => @jid}, [Node.create("composing", %{}, nil)])
      )

      assert_receive {:amarula, :presence_update, %{presence: :composing}}
    end

    test "a malformed chatstate (no child) is dropped without crashing", ctx do
      inject(ctx, Node.create("chatstate", %{"from" => @jid}, nil))
      refute_receive {:amarula, :presence_update, _}, 100
      assert Process.alive?(ctx.pid)
    end
  end

  # --- delivery/read receipts (non-retry) ---

  describe "inbound receipt" do
    test "a read receipt is acked and surfaced as :receipt_update", ctx do
      node =
        Node.create(
          "receipt",
          %{"from" => @jid, "id" => "3EB0AAAA", "type" => "read", "t" => "1700000002"},
          nil
        )

      inject(ctx, node)

      ack = recv_frame()
      assert ack.tag == "ack"
      assert attr(ack, "class") == "receipt"
      assert attr(ack, "id") == "3EB0AAAA"

      assert_receive {:amarula, :receipt_update, receipt}
      assert receipt.status == :read
      assert receipt.message_ids == ["3EB0AAAA"]
      assert %Amarula.Address{user: "10000000001"} = receipt.from
    end

    test "a top-level <status> stanza is acked with class=status (Baileys #2866)", ctx do
      node =
        Node.create(
          "status",
          %{
            "from" => "status@broadcast",
            "id" => "STATNODE1",
            "participant" => @jid,
            "type" => "media"
          },
          nil
        )

      inject(ctx, node)

      ack = recv_frame()
      assert ack.tag == "ack"
      assert attr(ack, "class") == "status"
      assert attr(ack, "id") == "STATNODE1"
      assert attr(ack, "to") == "status@broadcast"
      assert attr(ack, "participant") == @jid
      assert attr(ack, "type") == "media"
    end
  end

  # --- learn_own_push_name (PUSH_NAME history sync) ---

  describe "learning our own push name" do
    @describetag creds_opts: [name: "~"]

    test "adopts our real name from the sync, persists it, and re-sends presence", ctx do
      result = history_result(push_names: [{@me_jid, "Real Name"}])
      send(ctx.pid, {:history_sync_result, result})

      # The consumer sees the history sync itself.
      assert_receive {:amarula, :history_sync, ^result}

      # The learned name is persisted into creds…
      assert Connection.get_auth_creds(ctx.pid).me.name == "Real Name"

      # …and presence is refreshed with it (mark_online defaults to true).
      presence = recv_frame()
      assert presence.tag == "presence"
      assert attr(presence, "name") == "Real Name"
      assert attr(presence, "type") == "available"
    end

    test "someone else's push name does not overwrite ours", ctx do
      send(ctx.pid, {:history_sync_result, history_result(push_names: [{@jid, "Not Me"}])})
      assert_receive {:amarula, :history_sync, _}

      assert Connection.get_auth_creds(ctx.pid).me.name == "~"
      refute_receive {:frame_out, _}, 100
    end

    @tag creds_opts: [name: "Already Real"]
    test "a real (non-placeholder) name is never replaced", ctx do
      send(
        ctx.pid,
        {:history_sync_result, history_result(push_names: [{@me_jid, "Different"}])}
      )

      assert_receive {:amarula, :history_sync, _}
      assert Connection.get_auth_creds(ctx.pid).me.name == "Already Real"
      refute_receive {:frame_out, _}, 100
    end
  end

  describe "history-sync LID↔PN mappings" do
    test "persists the pairs and emits :lid_mapping_update", ctx do
      pairs = [{"111@lid", "5511999999999@s.whatsapp.net"}]
      send(ctx.pid, {:history_sync_result, history_result(lid_mappings: pairs)})

      assert_receive {:amarula, :history_sync, _}

      assert_receive {:amarula, :lid_mapping_update,
                      [%{lid: %Amarula.Address{user: "111"}, pn: %Amarula.Address{}}]}

      # Persisted, so a later send resolves the LID without a server query.
      conn = Connection.get_conn(ctx.pid)
      assert LidMappingFileStore.lid_for_pn(conn, "5511999999999@s.whatsapp.net") == "111"

      # Store-and-emit only: a history blob names every contact you've ever
      # chatted with, so asserting sessions here would fetch a prekey bundle for
      # each one. Sends establish them lazily instead.
      refute_receive {:frame_out, _}, 100
    end

    test "does not re-emit a mapping already known", ctx do
      pairs = [{"222@lid", "5511888888888@s.whatsapp.net"}]

      send(ctx.pid, {:history_sync_result, history_result(lid_mappings: pairs)})
      assert_receive {:amarula, :lid_mapping_update, [_]}

      # The same blob arriving again (a re-sync) is not news to the consumer.
      send(ctx.pid, {:history_sync_result, history_result(lid_mappings: pairs)})
      assert_receive {:amarula, :history_sync, _}
      refute_receive {:amarula, :lid_mapping_update, _}, 100
    end

    test "survives a result map that carries no mappings key", ctx do
      # A partial result (an older HistorySync, or a plugin-built map) must not
      # take the connection down.
      partial = %{sync_type: :PUSH_NAME, chats: [], contacts: [], push_names: []}
      send(ctx.pid, {:history_sync_result, partial})

      assert_receive {:amarula, :history_sync, _}
      assert Process.alive?(ctx.pid)
    end
  end

  defp history_result(opts) do
    %{
      sync_type: :PUSH_NAME,
      chats: [],
      contacts: [],
      push_names: Keyword.get(opts, :push_names, []),
      messages: [],
      status_messages: [],
      lid_mappings: Keyword.get(opts, :lid_mappings, [])
    }
  end

  describe "media retry (server-error receipt ↔ mediaretry notification)" do
    test "sends a server-error receipt, then resolves the caller with the refreshed path", ctx do
      media_key = :crypto.strong_rand_bytes(32)
      msg = media_msg(media_key)

      # retry_media/2 parks on a GenServer.call — drive it from a Task so the test
      # stays free to observe the receipt and inject the phone's reply.
      task = Task.async(fn -> Amarula.retry_media(ctx.pid, msg) end)

      receipt = recv_frame()
      assert receipt.tag == "receipt"
      assert attr(receipt, "type") == "server-error"
      # Addressed to our own (non-AD) user jid.
      assert attr(receipt, "to") == @me_jid

      rmr = NodeUtils.get_binary_node_child(receipt, "rmr")
      assert attr(rmr, "jid") == @jid
      assert attr(rmr, "from_me") == "false"
      # 1:1 chat → no participant on the <rmr>.
      assert attr(rmr, "participant") == nil

      inject(ctx, mediaretry_notification(msg.id, media_key, :SUCCESS, "/v/new/path"))

      assert {:ok, %Amarula.Content.Media{direct_path: "/v/new/path", media_key: ^media_key}} =
               Task.await(task)
    end

    test "surfaces <error code=2> as {:error, :not_on_phone}", ctx do
      media_key = :crypto.strong_rand_bytes(32)
      msg = media_msg(media_key)

      task = Task.async(fn -> Amarula.retry_media(ctx.pid, msg) end)
      _receipt = recv_frame()

      error_notif = %Node{
        tag: "notification",
        attrs: %{"id" => msg.id, "type" => "mediaretry", "from" => @jid},
        content: [%Node{tag: "error", attrs: %{"code" => "2"}, content: nil}]
      }

      inject(ctx, error_notif)
      assert {:error, :not_on_phone} = Task.await(task)
    end

    test "a non-media message is rejected in-process, never touching the socket", ctx do
      text = %Amarula.Msg{
        channel: Amarula.Address.pn("10000000001"),
        type: :text,
        content: "hi",
        raw: %Proto.Message{}
      }

      assert {:error, :not_media} = Amarula.retry_media(ctx.pid, text)
      refute_receive {:frame_out, _}, 100
    end
  end

  # A minimal 1:1 media %Msg{} to retry, keyed by `media_key`.
  defp media_msg(media_key) do
    %Amarula.Msg{
      id: "MEDIARETRY1",
      channel: Amarula.Address.pn("10000000001"),
      from: Amarula.Address.pn("10000000001"),
      to: Amarula.Address.pn("10000000002"),
      from_me: false,
      type: :media,
      content: %Amarula.Content.Media{
        kind: :image,
        media_key: media_key,
        direct_path: "/old/path"
      },
      raw: %Proto.Message{}
    }
  end

  # --- secret-encrypted message edits (#30) ---

  describe "secret-encrypted message edits (#30)" do
    test "an inbound message's secret is stashed and a MESSAGE_EDIT envelope surfaces as :edit",
         ctx do
      secret = :crypto.strong_rand_bytes(32)

      inject(ctx, plaintext_message("ORIG1", @jid, text_with_secret("original", secret)))
      assert_receive {:amarula, :messages_upsert, %{messages: [%{type: :text}]}}
      assert %{tag: "receipt"} = recv_frame()

      inject(ctx, plaintext_message("EDIT1", @jid, edit_envelope_msg("ORIG1", @jid, secret)))

      assert_receive {:amarula, :messages_upsert, %{messages: [msg]}}

      assert %Amarula.Msg{type: :edit, content: %Amarula.Content.Edit{text: "corrected"} = edit} =
               msg

      # The edited message is the PEER's (inbound), so the remapped key is
      # account-level @jid + from_me: false (#46/#47).
      assert edit.key == {@jid, "ORIG1", false}
      assert %{tag: "receipt"} = recv_frame()
    end

    test "an envelope targeting an unknown message falls through as :other (still receipted)",
         ctx do
      secret = :crypto.strong_rand_bytes(32)
      inject(ctx, plaintext_message("EDIT1", @jid, edit_envelope_msg("NEVER_SEEN", @jid, secret)))

      assert_receive {:amarula, :messages_upsert, %{messages: [%{type: :other}]}}
      assert %{tag: "receipt"} = recv_frame()
    end

    test "a group edit from a different member than the author is suppressed", ctx do
      group = "123456789-123456@g.us"
      forger = "10000000009@s.whatsapp.net"
      secret = :crypto.strong_rand_bytes(32)

      inject(
        ctx,
        plaintext_message("ORIG1", group, text_with_secret("original", secret), %{
          "participant" => @jid
        })
      )

      assert_receive {:amarula, :messages_upsert, %{messages: [%{type: :text}]}}

      # The forger knows the group message's secret and encrypts a valid envelope
      # under their own jid — the author check must still reject it.
      envelope = edit_envelope_msg("ORIG1", forger, secret, target_participant: @jid)

      inject(
        ctx,
        plaintext_message("EDIT1", group, envelope, %{"participant" => forger})
      )

      assert_receive {:amarula, :messages_upsert, %{messages: [%{type: :other}]}}
    end

    test "a LID-form envelope decrypts via the LID↔PN fallback", ctx do
      lid = "200000000000009@lid"
      secret = :crypto.strong_rand_bytes(32)

      {_count, _new} = LidMappingFileStore.store_mappings(ctx.conn, [{lid, @jid}])

      # The original arrives PN-addressed; the editor encrypts with LID forms.
      inject(ctx, plaintext_message("ORIG1", @jid, text_with_secret("original", secret)))
      assert_receive {:amarula, :messages_upsert, %{messages: [%{type: :text}]}}

      inject(ctx, plaintext_message("EDIT1", @jid, edit_envelope_msg("ORIG1", lid, secret)))

      assert_receive {:amarula, :messages_upsert, %{messages: [%{type: :edit}]}}
    end
  end

  # A <message> whose <enc type="plaintext"> carries an encoded proto — rides the
  # real decrypt path with no Signal session needed.
  # --- offline-queue delivery flag (#95) ---

  describe "offline delivery flag (#95)" do
    test "an offline-marked stanza yields offline: true and is still receipted", ctx do
      text = %Proto.Message{conversation: "queued"}
      inject(ctx, plaintext_message("OFF1", @jid, text, %{"offline" => "1"}))

      assert_receive {:amarula, :messages_upsert, %{messages: [%{type: :text, offline: true}]}}
      assert %{tag: "receipt"} = recv_frame()
    end

    test "a live stanza interleaved with backlog yields offline: false", ctx do
      inject(
        ctx,
        plaintext_message("OFF1", @jid, %Proto.Message{conversation: "a"}, %{"offline" => "1"})
      )

      inject(ctx, plaintext_message("LIVE1", @jid, %Proto.Message{conversation: "b"}))

      assert_receive {:amarula, :messages_upsert, %{id: "OFF1", messages: [%{offline: true}]}}
      assert_receive {:amarula, :messages_upsert, %{id: "LIVE1", messages: [%{offline: false}]}}
    end

    test "captionless media keeps the flag", ctx do
      image = %Proto.Message{imageMessage: %Proto.Message.ImageMessage{mimetype: "image/jpeg"}}
      inject(ctx, plaintext_message("OFFIMG1", @jid, image, %{"offline" => "1"}))

      assert_receive {:amarula, :messages_upsert, %{messages: [%{type: :media, offline: true}]}}
    end

    test "offline=\"0\" is treated as live (offline: false, Baileys #2840)", ctx do
      text = %Proto.Message{conversation: "online with zero"}
      inject(ctx, plaintext_message("OFFZERO1", @jid, text, %{"offline" => "0"}))

      assert_receive {:amarula, :messages_upsert,
                      %{id: "OFFZERO1", messages: [%{type: :text, offline: false}]}}
    end
  end

  defp plaintext_message(id, from, %Proto.Message{} = proto, attrs \\ %{}) do
    enc = Node.create("enc", %{"type" => "plaintext", "v" => "2"}, Proto.Message.encode(proto))

    Node.create(
      "message",
      Map.merge(%{"from" => from, "id" => id, "t" => "1700000000"}, attrs),
      [enc]
    )
  end

  defp text_with_secret(text, secret) do
    %Proto.Message{
      conversation: text,
      messageContextInfo: %Proto.MessageContextInfo{messageSecret: secret}
    }
  end

  # A MESSAGE_EDIT envelope targeting `target_id`, encrypted the way the editor's
  # client would (bare normalized jids in the derivation).
  defp edit_envelope_msg(target_id, editor_jid, secret, opts \\ []) do
    target_key = %Proto.MessageKey{
      remoteJid: @jid,
      id: target_id,
      participant: opts[:target_participant]
    }

    editor = JID.jid_normalized_user(editor_jid)
    original_sender = (opts[:target_participant] || editor_jid) |> JID.jid_normalized_user()

    env =
      EditCrypto.encrypt_edit(MessageEncoder.edit(target_key, "corrected"), %{
        message_secret: secret,
        target_msg_id: target_id,
        original_sender_jid: original_sender,
        editor_jid: editor
      })

    %Proto.Message{secretEncryptedMessage: %{env | targetMessageKey: target_key}}
  end

  # A <notification type="mediaretry"> carrying a GCM-encrypted MediaRetryNotification,
  # exactly as the phone answers our server-error receipt.
  defp mediaretry_notification(msg_id, media_key, result, direct_path) do
    iv = :crypto.strong_rand_bytes(12)

    payload =
      Proto.MediaRetryNotification.encode(%Proto.MediaRetryNotification{
        stanzaId: msg_id,
        result: result,
        directPath: direct_path
      })

    {:ok, enc_p} = Crypto.aes_encrypt_gcm(payload, Media.retry_key(media_key), iv, msg_id)

    %Node{
      tag: "notification",
      attrs: %{"id" => msg_id, "type" => "mediaretry", "from" => @jid},
      content: [
        %Node{
          tag: "encrypt",
          attrs: %{},
          content: [
            %Node{tag: "enc_p", attrs: %{}, content: enc_p},
            %Node{tag: "enc_iv", attrs: %{}, content: iv}
          ]
        }
      ]
    }
  end

  describe "a handler that raises on a bad node" do
    test "skips the node, acks it, emits telemetry, and keeps the connection up", ctx do
      ref = attach_telemetry([[:amarula, :node, :exception]])
      # A non-binary `from` makes the message handler raise (FunctionClauseError).
      bad = Node.create("message", %{"from" => 1, "id" => "BAD1", "type" => "text"}, [])

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          inject(ctx, bad)
          :sys.get_state(ctx.pid)
        end)

      assert Process.alive?(ctx.pid)
      assert log =~ "Handler for message (message) raised"

      assert_receive {[:amarula, :node, :exception], ^ref, %{count: 1},
                      %{tag: "message", route: :message, kind: FunctionClauseError}}

      assert_receive {:frame_out, %Node{tag: "ack"} = ack}
      assert attr(ack, "id") == "BAD1"
      assert attr(ack, "class") == "message"
    end
  end
end
