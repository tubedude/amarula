defmodule Amarula.Protocol.Socket.LoginTest do
  use ExUnit.Case, async: true

  alias Amarula.Protocol.Binary.{Node, NodeUtils}
  alias Amarula.Protocol.Socket.Login

  # The handshake transforms (client_hello/server_hello/complete) delegate to
  # ConnectionValidator/NoiseHandler (covered by their own tests + the live
  # pairing run). Here we cover the pure login-bootstrap stanza builders.

  test "digest_iq builds <iq get xmlns=encrypt><digest/>" do
    iq = Login.digest_iq()
    attrs = Map.new(iq.attrs)
    assert attrs["type"] == "get"
    assert attrs["xmlns"] == "encrypt"
    assert %Node{tag: "digest"} = NodeUtils.get_binary_node_child(iq, "digest")
  end

  test "unified_session_node builds <ib><unified_session id=>" do
    node = Login.unified_session_node()
    assert node.tag == "ib"
    us = NodeUtils.get_binary_node_child(node, "unified_session")
    assert %Node{tag: "unified_session"} = us
    # id is a string of an integer in [0, 7 days in ms)
    {id, ""} = Integer.parse(NodeUtils.get_attr(us, "id"))
    assert id >= 0 and id < 7 * 24 * 60 * 60 * 1000
  end

  test "client_hello returns {:ok, frame, handshake_state} for valid creds" do
    creds = Amarula.Protocol.Auth.AuthUtils.init_auth_creds()
    config = %{version: [2, 3000, 1_035_194_821], browser: ["Mac OS", "Chrome", "1"]}

    assert {:ok, frame, handshake_state} = Login.client_hello(creds, config)
    assert is_binary(frame) and byte_size(frame) > 0
    assert is_map(handshake_state) and Map.has_key?(handshake_state, :noise_state)
  end

  describe "stream_error_details/1" do
    test "maps <conflict type=\"replaced\"/> without code to 440" do
      node = %Node{
        tag: "stream:error",
        attrs: %{},
        content: [%Node{tag: "conflict", attrs: %{"type" => "replaced"}, content: nil}]
      }

      assert Login.stream_error_details(node) == {440, "replaced"}
    end

    test "maps bare <conflict/> without code or type to 440" do
      node = %Node{
        tag: "stream:error",
        attrs: %{},
        content: [%Node{tag: "conflict", attrs: %{}, content: nil}]
      }

      assert Login.stream_error_details(node) == {440, "conflict"}
    end

    test "maps <conflict type=\"device_removed\"/> without code to 401" do
      node = %Node{
        tag: "stream:error",
        attrs: %{},
        content: [%Node{tag: "conflict", attrs: %{"type" => "device_removed"}, content: nil}]
      }

      assert Login.stream_error_details(node) == {401, "device_removed"}
    end

    test "honours explicit code attributes on stream:error" do
      assert Login.stream_error_details(%Node{
               tag: "stream:error",
               attrs: %{"code" => "515"},
               content: [%Node{tag: "xml-not-well-formed", attrs: %{}, content: nil}]
             }) == {515, "xml-not-well-formed"}

      assert Login.stream_error_details(%Node{
               tag: "stream:error",
               attrs: %{"code" => "401"},
               content: [
                 %Node{tag: "conflict", attrs: %{"type" => "device_removed"}, content: nil}
               ]
             }) == {401, "device_removed"}

      assert Login.stream_error_details(%Node{
               tag: "stream:error",
               attrs: %{"code" => "403"},
               content: nil
             }) == {403, "unknown"}

      assert Login.stream_error_details(%Node{
               tag: "stream:error",
               attrs: %{"code" => "503"},
               content: nil
             }) == {503, "unknown"}
    end

    test "falls back to 500 for non-conflict codeless stream errors" do
      assert Login.stream_error_details(%Node{
               tag: "stream:error",
               attrs: %{},
               content: [%Node{tag: "ack", attrs: %{}, content: nil}]
             }) == {500, "ack"}

      assert Login.stream_error_details(%Node{tag: "stream:error", attrs: %{}, content: nil}) ==
               {500, "unknown"}
    end
  end

  describe "connection_failure_reason/1" do
    test "parses integer reason codes" do
      assert Login.connection_failure_reason(%Node{
               tag: "failure",
               attrs: %{"reason" => "401", "location" => "rva"},
               content: nil
             }) == 401

      assert Login.connection_failure_reason(%Node{
               tag: "failure",
               attrs: %{"reason" => "403"},
               content: nil
             }) == 403

      assert Login.connection_failure_reason(%Node{
               tag: "failure",
               attrs: %{"reason" => "503"},
               content: nil
             }) == 503
    end

    test "keeps non-integer reasons and defaults missing/blank to \"unknown\"" do
      assert Login.connection_failure_reason(%Node{
               tag: "failure",
               attrs: %{"reason" => "401abc"},
               content: nil
             }) == "401abc"

      assert Login.connection_failure_reason(%Node{
               tag: "failure",
               attrs: %{"reason" => "custom"},
               content: nil
             }) == "custom"

      assert Login.connection_failure_reason(%Node{tag: "failure", attrs: %{}, content: nil}) ==
               "unknown"

      assert Login.connection_failure_reason(%Node{
               tag: "failure",
               attrs: %{"reason" => ""},
               content: nil
             }) == "unknown"
    end
  end

  describe "classify_disconnect/1" do
    test "classifies 401, 403, and 440 stream errors and failures as terminal" do
      assert %{code: 401, reason: :logged_out, terminal?: true} =
               Login.classify_disconnect({:stream_error, 401, "device_removed"})

      assert %{code: 440, reason: :replaced, terminal?: true} =
               Login.classify_disconnect({:stream_error, 440, "replaced"})

      assert %{code: 403, reason: :forbidden, terminal?: true} =
               Login.classify_disconnect({:stream_error, 403, "unknown"})

      assert %{code: 401, reason: :logged_out, terminal?: true} =
               Login.classify_disconnect({:connection_failure, 401})

      assert %{code: 403, reason: :forbidden, terminal?: true} =
               Login.classify_disconnect({:connection_failure, 403})

      assert %{code: 440, reason: :replaced, terminal?: true} =
               Login.classify_disconnect({:connection_failure, 440})
    end

    test "classifies transient stream errors, failures, and transport errors as non-terminal" do
      assert %{code: 503, reason: :unavailable_service, terminal?: false} =
               Login.classify_disconnect({:stream_error, 503, "unknown"})

      assert %{code: 500, reason: :bad_session, terminal?: false} =
               Login.classify_disconnect({:stream_error, 500, "ack"})

      assert %{code: 515, reason: :restart_required, terminal?: false} =
               Login.classify_disconnect({:stream_error, 515, "xml-not-well-formed"})

      assert %{code: 503, reason: :unavailable_service, terminal?: false} =
               Login.classify_disconnect({:connection_failure, 503})

      assert %{code: nil, reason: :connection_failure, terminal?: false} =
               Login.classify_disconnect({:connection_failure, "unknown"})

      assert %{code: nil, reason: :timeout, terminal?: false} =
               Login.classify_disconnect(:timeout)

      assert %{code: nil, reason: :xml_stream_end, terminal?: false} =
               Login.classify_disconnect(:xml_stream_end)

      assert %{code: nil, reason: :socket_closed, terminal?: false} =
               Login.classify_disconnect({:socket_closed, :remote})

      assert %{code: nil, reason: :connection_error, terminal?: false} =
               Login.classify_disconnect(:econnreset)
    end
  end
end
