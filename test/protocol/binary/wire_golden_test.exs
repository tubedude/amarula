defmodule Amarula.Protocol.Binary.WireGoldenTest do
  @moduledoc """
  Pins the exact bytes of the main outbound stanzas (#114). A builder or encoder
  change that alters what goes on the wire fails here, even if every
  shape-level test still passes.

  Fixtures live in `test/fixtures/wire/<name>.hex`. After a deliberate wire
  change, regenerate them and review the diff:

      AMARULA_UPDATE_GOLDENS=1 mix test test/protocol/binary/wire_golden_test.exs
  """
  use ExUnit.Case, async: true

  alias Amarula.Connection.{PreKeyOps, Receive, SessionOps}
  alias Amarula.Protocol.Binary.{Decoder, Encoder, Node}
  alias Amarula.Protocol.Messages.{ConversationSender, Relay}
  alias Amarula.Protocol.Proto
  alias Amarula.Protocol.Receipt
  alias Amarula.Protocol.Signal.PreKeys
  alias Amarula.Protocol.Socket.Login
  alias Amarula.Protocol.USync

  @dir "test/fixtures/wire"
  @update? System.get_env("AMARULA_UPDATE_GOLDENS") in ["1", "true"]

  @peer "15550001111@s.whatsapp.net"
  @group "120363000000000000@g.us"
  @me "15559990000:3@s.whatsapp.net"

  defp account do
    %Proto.ADVSignedDeviceIdentity{
      details: <<1, 2, 3, 4>>,
      accountSignatureKey: :binary.copy(<<0xA1>>, 32),
      accountSignature: :binary.copy(<<0xA2>>, 64),
      deviceSignature: :binary.copy(<<0xA3>>, 64)
    }
  end

  defp key(byte), do: :binary.copy(<<byte>>, 32)

  defp creds do
    %{
      registration_id: 0x01020304,
      signed_identity_key: %{public: key(0x11)},
      signed_pre_key: %{
        key_id: 7,
        key_pair: %{public: key(0x22)},
        signature: :binary.copy(<<0x33>>, 64)
      },
      account: account(),
      # one prekey already generated but not uploaded → nothing random is minted
      pre_keys: %{5 => %{public: key(0x44)}},
      next_pre_key_id: 6,
      first_unuploaded_pre_key_id: 5
    }
  end

  defp incoming(attrs), do: %Node{tag: "message", attrs: attrs, content: nil}

  defp stanzas do
    devices = [
      {"15550001111:0@s.whatsapp.net", :pkmsg, <<0xC0, 0xC1>>},
      {"15550001111:2@s.whatsapp.net", :msg, <<0xC2>>}
    ]

    {:ok, dm_text} = Relay.build_multi_device_stanza("3EB0TEXT", @peer, devices, account())

    {:ok, dm_media} =
      Relay.build_multi_device_stanza("3EB0MEDIA", @peer, devices, account(),
        enc_attrs: %{"mediatype" => "image"}
      )

    {:ok, dm_delete} =
      Relay.build_multi_device_stanza("3EB0DEL", @peer, [List.last(devices)], account(),
        edit: "7"
      )

    {:ok, group_text} =
      Relay.build_group_stanza("3EB0GRP", @group, <<0xD0, 0xD1>>, devices, account(),
        timestamp: 1_700_000_000
      )

    {:ok, usync_devices} =
      USync.new()
      |> USync.with_context("message")
      |> USync.with_user(%{id: @peer})
      |> USync.with_protocol(:devices)
      |> USync.with_protocol(:lid)
      |> USync.build_iq("sid-1")

    failed = incoming(%{"id" => "IN1", "from" => @peer, "t" => "1700000001"})
    {_creds, keys} = Receive.retry_keys_node(creds())
    state = %{auth_creds: %{me: %{id: @me}}}

    %{
      "message_dm_text" => dm_text,
      "message_dm_media" => dm_media,
      "message_dm_delete" => dm_delete,
      "message_group_text" => group_text,
      "receipt_delivery" => Receive.delivery_receipt(state, failed),
      "receipt_read" => Receipt.read(["IN1", "IN2"], @peer, nil, 1_700_000_002),
      "receipt_retry" => Receive.retry_receipt(failed, 1, 0x01020304, []),
      "receipt_retry_keys" => Receive.retry_receipt(failed, 2, 0x01020304, [keys]),
      "iq_usync_devices" => usync_devices,
      "iq_bundle_fetch" => ConversationSender.bundle_iq([@peer, "123456789@lid"]),
      "iq_session_refresh" => SessionOps.force_refresh_iq([@peer]),
      "iq_prekey_count" => PreKeyOps.count_query_node(),
      "iq_prekey_upload" => elem(PreKeys.get_next_pre_keys_node(creds(), 1), 1),
      "iq_digest" => Login.digest_iq()
    }
  end

  for name <- ~w(message_dm_text message_dm_media message_dm_delete message_group_text
                 receipt_delivery receipt_read receipt_retry receipt_retry_keys
                 iq_usync_devices iq_bundle_fetch iq_session_refresh
                 iq_prekey_count iq_prekey_upload iq_digest) do
    test "#{name} matches its golden" do
      check(unquote(name), Map.fetch!(stanzas(), unquote(name)))
    end
  end

  defp check(name, node) do
    {:ok, bytes} = Encoder.encode(node)
    path = Path.join(@dir, name <> ".hex")

    if @update? do
      File.mkdir_p!(@dir)
      File.write!(path, Base.encode16(bytes, case: :lower) <> "\n")
    else
      golden = path |> File.read!() |> String.trim() |> Base.decode16!(case: :lower)
      # decoded first, for a readable diff; then the bytes (catches attr order)
      assert Decoder.decode(bytes) == Decoder.decode(golden)
      assert bytes == golden
    end
  end
end
