defmodule Amarula.Protocol.Socket.Types do
  @moduledoc """
  Types and behaviors for WebSocket layer implementation.
  """

  @type connection_state :: :connecting | :connected | :disconnected | :reconnecting | :closed

  @type websocket_config :: %{
          url: String.t(),
          connect_timeout_ms: non_neg_integer(),
          keep_alive_interval_ms: non_neg_integer(),
          headers: [{String.t(), String.t()}],
          origin: String.t(),
          agent: term()
        }

  @type websocket_event ::
          {:open, term()}
          | {:close, term()}
          | {:error, term()}
          | {:message, binary()}
          | {:ping, term()}
          | {:pong, term()}
          | {:frame, binary()}

  @type disconnect_reason ::
          :logged_out
          | :replaced
          | :forbidden
          | :restart_required
          | :bad_session
          | :unavailable_service
          | :connection_lost
          | :connection_closed
          | :multidevice_mismatch
          | :stream_error
          | :connection_failure
          | :timeout
          | :handshake_timeout
          | :server_response_timeout
          | :xml_stream_end
          | :socket_closed
          | :qr_timeout
          | :pairing_error
          | :connection_error

  @type disconnect_info :: %{
          code: integer() | nil,
          reason: disconnect_reason(),
          terminal?: boolean(),
          error: term()
        }

  @type connection_update :: %{
          required(:connection) => connection_state(),
          required(:received_pending_notifications) => boolean(),
          required(:qr) => String.t() | nil,
          optional(:reason) => disconnect_reason(),
          optional(:last_disconnect) => disconnect_info()
        }

  @type socket_config :: %{
          wa_websocket_url: String.t(),
          connect_timeout_ms: non_neg_integer(),
          keep_alive_interval_ms: non_neg_integer(),
          logger: module(),
          browser: map(),
          auth: map(),
          print_qr_in_terminal: boolean(),
          default_query_timeout_ms: non_neg_integer(),
          transaction_opts: map(),
          qr_timeout: non_neg_integer(),
          make_signal_repository: function()
        }

  @doc """
  Behavior for WebSocket client implementations. Connection lifecycle is
  process lifecycle: `start_link` connects, `close/1` (or killing the process)
  disconnects — there are no separate connect/state-predicate callbacks.
  """
  @callback close() :: :ok | {:error, term()}
  @callback send_data(data :: binary() | iodata()) :: :ok | {:error, term()}
end
