defmodule Amarula.Protocol.Messages.ConversationSender do
  @moduledoc """
  Per-recipient send process. One `ConversationSender` exists per recipient JID;
  all sends to that recipient funnel through it and run **one at a time**.
  Different recipients run in parallel under the DynamicSupervisor.

  ## Why a process per recipient — it is a *lock*, not a cache

  The Sender holds **no state of its own** — not even the ratchet. Encrypting a
  message is a `load → advance → store` against the **shared** Signal session in
  Storage (see `encrypt_for_device/2`): load the session record, advance the
  ratchet (pure), write the advanced record back. That read-modify-write is **not
  atomic**. If two sends to the *same* recipient ran concurrently, both could load
  the same record, advance from the same point, and store — a lost update that
  **forks the ratchet** and corrupts the session.

  So the Sender exists to **serialize** that read-modify-write, not to hold it. Its
  mailbox is the lock: cast #2's `load` can't begin until cast #1's `store` has
  finished. One process per recipient gives exactly the right granularity — serial
  *within* a recipient (ratchet-safe), parallel *across* recipients (throughput).
  This is why a bare `Task` per send would be wrong (no per-recipient mutual
  exclusion → forked ratchets) and why a single shared process would be wrong (no
  cross-recipient parallelism). Because it holds nothing, a Sender is cheap to lose
  and respawn, and current credentials are handed to it per send (creds mutate
  after login, so a cached snapshot would encrypt stale).

  A send is a branchless pipe of `ctx -> ctx` steps that block on IQ round-trips
  through `Connection` (the sole websocket owner):

      ctx
      |> resolve_devices()   # device-list cache, else a USync query
      |> ensure_sessions()   # session files, else a prekey-bundle fetch
      |> encrypt()           # per device; plain vs DSM; advance ratchet
      |> relay()             # frame + send the <participants> stanza

  Each step that needs server data calls `Connection.query_iq/2`, which
  blocks until the matching websocket reply arrives. A step failure crashes the
  process (the DynamicSupervisor reaps it); the pipe carries no error branches.

  ## Lifecycle & registry presence

  **Identity.** A sender's identity *is* its `{instance_id, recipient_jid}` pair.
  It is registered in the app-level `Amarula.InstanceRegistry` under that key
  (namespaced by `instance_id` so two connections don't collide on a shared
  recipient) — so at most one sender per recipient per connection exists at a
  time, and `deliver/2` is a find-or-start on that key.

  **Birth (lazy).** Started on the first `deliver/2` to a recipient with no live
  sender: find-or-start via `Registry.lookup` → else `DynamicSupervisor.start_child`.
  The `{:error, {:already_started, pid}}` branch makes the start race-safe even
  though, in practice, only `Connection` calls `deliver` (single process, so no
  concurrent start for the same recipient).

  **Registration.** Automatic, via the `:via` name in `start_link` — the Registry
  registers the pid on start and **auto-unregisters it on death** (it monitors the
  pid). So a dead sender's key vanishes; there are never stale registry entries to
  reap.

  **Life.** Serializes all sends to its recipient — one pipe at a time, so the
  ratchet's load-modify-store can't interleave (see the lock note above).
  Different recipients run in parallel. Holds no durable state: sessions/keys live
  in Storage, the consumer's `from` is parked in `Connection`. So a sender is cheap
  to lose and cheap to respawn.

  **Death (three ways).**
    1. *Idle.* Each `:send` re-arms an idle timer (`idle_ms`, default 1s,
       overridable via `config[:sender_idle_ms]`); after that long with no further
       send it `{:stop, :normal}`s. It carries no durable state, so lingering buys
       only warm reuse — a quick follow-up to the same recipient skips a respawn +
       a session re-read from Storage. The short default keeps a fan-out to N
       one-shot recipients from leaving a long-lived process tail; a disk-backed
       store may want a larger value to cut re-reads under bursty traffic.
    2. *Crash.* A raise in the pipe (Signal error, USync blowup, bad bundle) kills
       it. `restart: :temporary` ⇒ the supervisor does NOT restart it; the next
       `deliver` respawns a fresh one. In-flight + queued sends are lost.
    3. *Shutdown.* The connection's supervision tree going down takes it too.
    All three auto-unregister the Registry key (the Registry's pid monitor).

  **Rebirth.** The next `deliver/2` to that recipient starts a fresh sender — no
  carried state; it re-reads sessions from Storage.

  **Crash ⇒ parked-send recovery.** Because the consumer's `from` lives in
  `Connection` (not in the dying sender), `Connection` monitors each sender and,
  on its `:DOWN`, fails every parked send for that recipient with
  `{:error, {:sender_crashed, reason}}` — promptly, instead of letting the caller
  hang to the ack-timeout. A `:normal` idle-stop fails nothing (no in-flight
  sends). See `Amarula.Connection` (`ensure_sender_monitor` / the `:DOWN` handler)
  and `docs/plans/SENDER_CRASH_FIX.plan.md`.
  """

  use GenServer, restart: :temporary
  require Logger

  alias Amarula.Protocol.Binary.{JID, Node}
  alias Amarula.Protocol.Crypto.Constants
  alias Amarula.Protocol.Groups.Metadata, as: GroupMetadata
  alias Amarula.Protocol.Messages.{MessageContent, MessageEncoder, Relay}
  alias Amarula.Protocol.Proto

  alias Amarula.Protocol.Signal.{
    DeviceListCache,
    LidMappingFileStore,
    SessionCustodian,
    SessionInjector,
    SessionRecord,
    SessionStore,
    TcTokenStore
  }

  alias Amarula.Protocol.Signal.Group.SenderKeyName

  alias Amarula.Connection
  alias Amarula.Protocol.USync

  # Idle linger before a drained sender stops. Short (1s) so a fan-out to N
  # one-shot recipients sheds its processes within a second, while still letting a
  # quick follow-up to the same recipient reuse the warm sender (skipping a
  # respawn + a re-read of the session from Storage). The sender holds no durable
  # state, so stopping and respawning is cheap.
  @idle_timeout_ms 1_000

  # --- API ---

  @doc """
  Hand a message to the recipient's sender (start-or-lookup), asynchronously. The
  send runs on the per-recipient process — serialized per recipient, parallel
  across recipients — so the CALLING process (Connection) is not blocked.

  `msg` carries `:msg_id`. The sender does NOT reply the consumer: it runs the
  pipe and, **only on failure**, reports back to `Connection` (`state.cm`), which
  owns the parked consumer `from`:

    * relay succeeded (frame written) → the sender reports **nothing**. Connection
      already parked the `from` and armed an ack-timeout at dispatch, so it simply
      awaits the server's `<ack>` (which resolves the caller) — a "frame went out"
      signal would be inert, so we don't send one.
    * pipe failed (not_on_whatsapp / IQ timeout / encrypt error / plugin halt)
      → `{:send_failed, msg_id, reason}`. No frame went out, so no `<ack>` will
      ever come; Connection replies the parked caller the failure immediately
      (instead of letting it hang to the ack-timeout).

  Returns `{:ok, pid}` — the (started or reused) sender pid, so Connection can
  monitor it and fail the recipient's parked sends if it crashes mid-pipe — or
  `{:error, reason}` if the sender could not be started (e.g. `:max_children`).
  A start failure is a recoverable send failure: Connection maps it to a
  `{:send_failed, msg_id, reason}` for the parked caller rather than crashing.
  """
  @spec deliver(keyword(), map()) :: {:ok, pid()} | {:error, term()}
  def deliver(opts, msg) do
    registry = Keyword.fetch!(opts, :registry)

    with {:ok, pid} <- find_or_start(registry, opts) do
      GenServer.cast(pid, {:send, msg})
      {:ok, pid}
    end
  end

  defp find_or_start(registry, opts) do
    case Registry.lookup(registry, sender_key(opts)) do
      [{pid, _}] -> {:ok, pid}
      [] -> start_child(opts)
    end
  end

  # Sender identity in the (shared, app-level) registry: namespaced by the
  # connection's `instance_id` so two connections sending to the same recipient
  # don't collide on one key.
  defp sender_key(opts) do
    {Keyword.fetch!(opts, :instance_id), Keyword.fetch!(opts, :recipient_jid)}
  end

  # Normalize every DynamicSupervisor.start_child/2 outcome to a tagged tuple.
  # A lost race (:already_started) is success — reuse the live sender. Anything
  # else ({:error, reason} | :ignore | {:error, :max_children}) is a recoverable
  # start failure, surfaced as {:error, reason} so the send fails cleanly instead
  # of raising a CaseClauseError inside Connection.
  defp start_child(opts) do
    spec = {__MODULE__, opts}

    case DynamicSupervisor.start_child(Keyword.fetch!(opts, :supervisor), spec) do
      {:ok, pid} -> {:ok, pid}
      {:error, {:already_started, pid}} -> {:ok, pid}
      :ignore -> {:error, :sender_start_ignored}
      {:error, reason} -> {:error, reason}
    end
  end

  def start_link(opts) do
    registry = Keyword.fetch!(opts, :registry)
    GenServer.start_link(__MODULE__, opts, name: {:via, Registry, {registry, sender_key(opts)}})
  end

  # --- GenServer ---

  @impl true
  def init(opts) do
    conn = Keyword.fetch!(opts, :conn)

    state = %{
      recipient_jid: Keyword.fetch!(opts, :recipient_jid),
      cm: Keyword.fetch!(opts, :cm),
      conn: conn,
      creds: Keyword.fetch!(opts, :creds),
      instance_id: Keyword.fetch!(opts, :instance_id),
      idle_ms: idle_ms(conn)
    }

    {:ok, state, state.idle_ms}
  end

  # Idle linger, overridable per connection via `config[:sender_idle_ms]`
  # (defaults to @idle_timeout_ms). A larger value keeps senders warm longer —
  # useful with a disk-backed session store to avoid re-reading the ratchet on
  # bursty traffic; a smaller one sheds processes faster after a fan-out.
  defp idle_ms(%{config: %{sender_idle_ms: ms}}) when is_integer(ms) and ms >= 0, do: ms
  defp idle_ms(_conn), do: @idle_timeout_ms

  @impl true
  def handle_cast({:send, %{msg_id: msg_id} = msg}, state) do
    # Report ONLY a failure back to Connection — NOT the consumer, and NOT on
    # success. Connection holds the parked `from` (under msg_id) and an armed
    # ack-timeout: a relayed frame just awaits the server <ack>, so "frame went
    # out" needs no message. A failure means no frame went out (no ack will come),
    # so Connection must reply the parked caller the failure immediately.
    case report(run_send(msg, state), msg_id) do
      :ok -> :noop
      failure -> send(state.cm, failure)
    end

    # Re-arm the idle timer: stay warm `state.idle_ms` for a quick follow-up to
    # this recipient, then stop (`handle_info(:timeout, …)`). While sends keep
    # arriving, each cast resets the timer, so a busy recipient never idles out.
    {:noreply, state, state.idle_ms}
  end

  @impl true
  def handle_info(:timeout, state) do
    Logger.debug("ConversationSender for #{state.recipient_jid} idle — stopping")
    {:stop, :normal, state}
  end

  # Map the pipe result to what Connection needs: nothing on success (`:ok`),
  # a {:send_failed, …} message on failure.
  defp report(:ok, _msg_id), do: :ok
  defp report({:error, reason}, msg_id), do: {:send_failed, msg_id, reason}
  defp report({:halted, reason}, msg_id), do: {:send_failed, msg_id, {:halted, reason}}

  # --- the send pipe ---

  defp run_send(%{msg_id: msg_id} = msg, state) do
    jid = state.recipient_jid
    kind = send_kind(jid)

    # Run the send plugin pipeline (before encrypt): steps may transform the
    # message or halt the send. The built-in retry-cache step records it here.
    stanza_attrs = Map.get(msg, :stanza_attrs, %{})
    enc_attrs = Map.get(msg, :enc_attrs, %{})

    case run_send_steps(state.conn, msg_id, jid, message_content(msg), stanza_attrs) do
      {:halt, reason} ->
        Logger.debug("Send #{msg_id} to #{jid} halted by a plugin: #{inspect(reason)}")
        {:halted, reason}

      {:cont, %{message: message}} ->
        store_own_lid_mapping(state)
        do_send(state, msg_id, jid, kind, message, stanza_attrs, enc_attrs, msg)
    end
  end

  defp send_kind("status@broadcast"), do: :status

  defp send_kind(jid) do
    if JID.jid_group?(jid), do: :group, else: :dm
  end

  # The plugin send pipeline. ctx carries the message + addressing + the scopes a
  # step needs (e.g. the retry cache). `stanza_attrs` rides along so the retry
  # cache can replay a peer/edit stanza verbatim on a retry-receipt resend.
  # Returns {:cont, ctx} (possibly transformed) or {:halt, reason}.
  defp run_send_steps(conn, msg_id, jid, message, stanza_attrs) do
    ctx = %{
      message: message,
      to: jid,
      profile: conn.profile,
      msg_id: msg_id,
      stanza_attrs: stanza_attrs,
      retry_cache: conn.retry_cache
    }

    Amarula.Plugin.run(conn.send_steps, ctx)
  end

  defp do_send(state, msg_id, jid, kind, message, stanza_attrs, enc_attrs, msg) do
    ctx = %{
      cm: state.cm,
      conn: state.conn,
      creds: state.creds,
      instance_id: state.instance_id,
      kind: kind,
      msg_id: msg_id,
      target_jid: jid,
      message: message,
      # Extra <message> stanza attrs (e.g. category/push_priority for a peer
      # message). Empty for a normal send.
      stanza_attrs: stanza_attrs,
      # Extra caller attrs for every <enc>; `mediatype`/`decrypt-fail` are derived
      # in `enc_attrs/1`.
      enc_attrs: enc_attrs,
      # The `edit` attr on the <message> stanza (see `edit_attr/1`). nil = none.
      edit_attr: edit_attr(message),
      # Who may see a status post (`:status` kind only). WhatsApp's server does not
      # know it: the sender picks the audience and hands each device our sender key.
      status_audience: Map.get(msg, :status_audience, []),
      retry: Map.get(msg, :retry),
      devices: [],
      participants: [],
      addressing_mode: nil,
      skmsg: nil
    }

    profile = state.conn.profile
    {media?, media_kind, bytes} = media_stats(message)

    # Telemetry span around the whole send. :stop carries duration + byte size +
    # media kind + the outcome (result/error_stage/error_reason), so an operator
    # can compute a send error rate off the one event. (Privacy: counts/kinds/
    # stage atoms only — no jid/content.)
    Amarula.Telemetry.span(
      [:amarula, :send],
      profile,
      %{kind: kind, media?: media?, media_kind: media_kind},
      fn ->
        {result, outcome} = run_pipe(ctx, msg_id, jid)
        {result, %{bytes: bytes}, outcome}
      end
    )
  end

  # Each stage returns {:ok, ctx} or {:error, {stage, reason}}; `with` threads the
  # happy path and stops at the first failure. A recoverable failure (e.g. a
  # timed-out IQ, an unreachable recipient) is logged and returned; unexpected
  # errors still crash the (disposable) process. Returns `{result, outcome}` —
  # the pipe result plus the JID-free outcome metadata for the send :stop event.
  defp run_pipe(ctx, msg_id, jid) do
    with {:ok, ctx} <- resolve_devices(ctx),
         :ok <- refresh_retry_session(ctx),
         {:ok, ctx} <- ensure_sessions(ctx),
         {:ok, ctx} <- encrypt(ctx),
         :ok <- relay(ctx) do
      maybe_issue_tctoken(ctx)
      {:ok, %{result: :ok, error_stage: nil, error_reason: nil}}
    else
      {:error, {_stage, _reason} = stage_reason} ->
        log_drop(msg_id, jid, stage_reason)
    end
  end

  defp log_drop(msg_id, jid, {stage, reason}) do
    Logger.error("Send #{msg_id} to #{jid} dropped at #{stage}: #{inspect(reason)}")
    {{:error, reason}, %{result: :error, error_stage: stage, error_reason: reason_tag(reason)}}
  end

  # The telemetry-safe reason: only a bounded atom (e.g. :not_on_whatsapp,
  # :timeout) may enter the payload — a non-atom reason (an error node, a tuple)
  # could embed a jid, so it is dropped and the stage atom carries the signal.
  defp reason_tag(reason) when is_atom(reason), do: reason
  defp reason_tag(_reason), do: nil

  # Byte size + media kind of an outgoing message, for telemetry. Media protos
  # carry fileLength; text/other report 0 bytes and media? = false.
  defp media_stats(%Proto.Message{} = message) do
    case MessageContent.classify(message) do
      {:media, kind, m} -> {true, kind, Map.get(m, :fileLength) || 0}
      _ -> {false, nil, 0}
    end
  end

  # A send carries either a ready %Proto.Message{} (:message) or :text shorthand.
  defp message_content(%{message: %Proto.Message{} = m}), do: m
  defp message_content(%{text: text}) when is_binary(text), do: MessageEncoder.text(text)

  # The `edit` stanza attr (whatsmeow getEditAttribute): "7" sender revoke, "8"
  # admin revoke (groups only, as Baileys), "1" edit, "2" pin. Removing a reaction
  # and undoing our own keep are sender revokes.
  defp edit_attr(%Proto.Message{protocolMessage: %{type: :REVOKE, key: key}})
       when not is_nil(key),
       do: if(key.fromMe != true and group_jid?(key.remoteJid), do: "8", else: "7")

  defp edit_attr(%Proto.Message{protocolMessage: %{type: :MESSAGE_EDIT}}), do: "1"
  defp edit_attr(%Proto.Message{reactionMessage: %{text: text}}) when text in ["", nil], do: "7"

  defp edit_attr(%Proto.Message{
         keepInChatMessage: %{keepType: :UNDO_KEEP_FOR_ALL, key: %{fromMe: true}}
       }),
       do: "7"

  defp edit_attr(%Proto.Message{pinInChatMessage: m}) when not is_nil(m), do: "2"
  defp edit_attr(_message), do: nil

  defp group_jid?(jid) when is_binary(jid), do: String.ends_with?(jid, "@g.us")
  defp group_jid?(_jid), do: false

  # Persist our own PN↔LID mapping so own-device bundle fetches resolve to the
  # LID wire jid (the server won't serve our own PN bundle).
  defp store_own_lid_mapping(%{creds: %{me: %{id: id, lid: lid}}} = state)
       when is_binary(id) and is_binary(lid) do
    LidMappingFileStore.store_mappings(state.conn, [{lid, id}])
  end

  defp store_own_lid_mapping(_state), do: :ok

  # Step 1: resolve the device set to encrypt for. DM = the recipient's (and our
  # own) devices. Group = every participant's (and our own) devices, after a
  # group-metadata fetch. Either way the result is a flat list of device maps.
  defp resolve_devices(%{kind: :group} = ctx) do
    with {:ok, devices, addressing_mode} <- group_devices(ctx) do
      select_retry_device(%{ctx | addressing_mode: addressing_mode}, devices)
    end
  end

  # Status: the caller's audience (+ our own devices) — a group whose member list
  # we are given instead of fetching. Sender identity follows Baileys' default
  # `lid` addressing.
  defp resolve_devices(%{kind: :status, status_audience: []}),
    do: {:error, {:resolve_devices, :no_audience}}

  defp resolve_devices(%{kind: :status} = ctx) do
    with {:ok, users, addressing_mode} <- resolve_status_audience(ctx),
         {:ok, devices} <- user_devices(ctx, users) do
      {:ok, %{ctx | devices: devices, addressing_mode: addressing_mode}}
    end
  end

  defp resolve_devices(%{kind: :dm, retry: %{requester: jid}} = ctx) do
    user =
      if own_device?(JID.decode(jid), ctx.creds.me), do: own_identity(ctx), else: ctx.target_jid

    with {:ok, devices} <- user_devices(ctx, [user]) do
      select_retry_device(ctx, devices)
    end
  end

  defp resolve_devices(%{kind: :dm} = ctx) do
    with {:ok, devices} <- user_devices(ctx, [ctx.target_jid | own_id_list(ctx)]) do
      # A peer-category send (PEER_DATA_OPERATION: placeholder resend, on-demand
      # history) is addressed to OURSELVES — every resolved device is our own, so
      # the recipient-devices guard below doesn't apply. Baileys sends these to
      # jidNormalizedUser(me.id) with no such check (sendPeerDataOperationMessage).
      #
      # A self-chat ("Message Yourself") targets our own account — every resolved
      # device is ours, so the recipient-devices guard below would reject it. It's
      # a real conversation though (Baileys allows sendMessage to me.id), so skip
      # the guard, exactly like the peer_send? carve-out.
      #
      # Otherwise: if the recipient resolved to no real devices, the number isn't
      # reachable on WhatsApp (unregistered / wrong number). Fail instead of
      # fabricating a device and producing a "sent" message the server silently
      # drops — Baileys#2635. The recipient must contribute at least one device
      # (our own devices don't count).
      if peer_send?(ctx) or self_send?(ctx) or recipient_devices?(ctx, devices) do
        {:ok, %{ctx | devices: devices}}
      else
        {:error, {:resolve_devices, :not_on_whatsapp}}
      end
    end
  end

  defp select_retry_device(%{retry: %{requester: jid}} = ctx, devices) when is_binary(jid) do
    addr = LidMappingFileStore.signal_address(ctx.conn, jid)

    device =
      Enum.find(devices, fn device ->
        LidMappingFileStore.signal_address(ctx.conn, device.jid) == addr
      end)

    if is_nil(device) or (ctx.kind == :group and hosted_device?(device)) do
      {:error, {:resolve_devices, :unknown_retry_device}}
    else
      {:ok, %{ctx | devices: [device]}}
    end
  end

  defp select_retry_device(ctx, devices), do: {:ok, %{ctx | devices: devices}}

  # WhatsApp rejects `status@broadcast` with error 400 / 479 when `<participants>`
  # mixes PN and LID JIDs, or when our own identity disagrees with the audience's
  # addressing domain (Baileys #2794 / #2841, whatsmeow #1293 / #1294).
  #
  # When our account has a LID (or the audience already includes a LID), resolve
  # any PN recipients that have a known LID mapping in `LidMappingFileStore`. Then
  # require a uniform addressing domain across the resolved audience and attach our
  # matching own identity (`me.lid` for `:lid`, `me.id` for `:pn`).
  defp resolve_status_audience(%{status_audience: audience, creds: %{me: me}, conn: conn}) do
    me_lid = Map.get(me, :lid)
    me_id = Map.get(me, :id)
    prefer_lid? = is_binary(me_lid) or Enum.any?(audience, &lid_domain_jid?/1)

    mapped =
      if prefer_lid? do
        Enum.map(audience, &LidMappingFileStore.wire_jid(conn, &1))
      else
        audience
      end

    {lids, pns} = Enum.split_with(mapped, &lid_domain_jid?/1)

    case {lids, pns, me_lid} do
      {_lids, [], lid} when is_binary(lid) ->
        {:ok, Enum.uniq(mapped ++ [JID.jid_normalized_user(lid)]), :lid}

      {[], _pns, _} ->
        own = if is_binary(me_id), do: [JID.jid_normalized_user(me_id)], else: []
        {:ok, Enum.uniq(mapped ++ own), :pn}

      _ ->
        {:error, {:resolve_devices, :mixed_status_addressing}}
    end
  end

  defp lid_domain_jid?(jid),
    do: JID.lid_user?(jid) or String.ends_with?(jid, "@hosted.lid")

  # A peer-category stanza targets our own devices (PEER_DATA_OPERATION).
  defp peer_send?(%{stanza_attrs: %{"category" => "peer"}}), do: true
  defp peer_send?(_), do: false

  # A self-chat: the target normalizes to our own account (id or lid), ignoring
  # device. Our own devices are the legitimate recipients here.
  defp self_send?(%{target_jid: target, creds: %{me: me}}) do
    target_user = JID.jid_normalized_user(target)
    mine = [me[:id], me[:lid]] |> Enum.reject(&is_nil/1) |> Enum.map(&JID.jid_normalized_user/1)
    target_user in mine
  end

  # The device set for a list of user jids: cache-hit users skip USync; misses
  # are fetched in one query. {:ok, flat device list} | {:error, {stage, reason}}.
  defp user_devices(ctx, users) do
    case DeviceListCache.get_many(ctx.conn, users) do
      {hits, []} -> {:ok, hits |> Map.values() |> List.flatten()}
      {_hits, _misses} -> usync_devices(ctx, users)
    end
  end

  # Group: fetch metadata → participant jids (+ our own) → their devices.
  # {:ok, devices, addressing_mode} | {:error, {stage, reason}}; the mode picks
  # our sender-key identity.
  defp group_devices(ctx) do
    iq = GroupMetadata.query_iq(ctx.target_jid)

    with {:ok, reply} <- Connection.query_iq(ctx.cm, iq),
         {:ok, meta} <- GroupMetadata.parse(reply) do
      store_participant_lid_mappings(ctx, meta)
      users = Enum.uniq(participant_user_jids(meta) ++ own_id_list(ctx))

      # user_devices already returns {:error, {stage, reason}} on failure, and
      # this inner `with` is in the body — its value goes straight back to the
      # caller without passing through the `else` below.
      with {:ok, devices} <- user_devices(ctx, users) do
        {:ok, devices, meta.addressing_mode}
      end
    else
      # So only query_iq/parse failures land here.
      error -> {:error, {:group_metadata, error}}
    end
  end

  # Persist PN↔LID pairs the metadata carried, so sessions for PN-USynced devices
  # resolve to the recipient's LID identity (matching how we receive from them).
  # A lid-group participant is {id: lid, phone_number: pn}; a pn-group one is
  # {id: pn, lid: lid} — either way pull the {lid, pn} when both are present.
  defp store_participant_lid_mappings(ctx, %{participants: parts}) do
    pairs =
      for p <- parts,
          {lid, pn} = participant_lid_pn(p),
          is_binary(lid) and is_binary(pn),
          do: {lid, pn}

    unless pairs == [], do: LidMappingFileStore.store_mappings(ctx.conn, pairs)
  end

  defp participant_lid_pn(%{id: id, lid: lid, phone_number: pn}) do
    cond do
      JID.lid_user?(id) -> {id, pn}
      is_binary(lid) -> {lid, id}
      true -> {nil, nil}
    end
  end

  # Participant jids to USync for devices. USync's device directory is keyed by
  # phone number, so for a lid-addressed group we look up each member's PN
  # (participant_pn), not their lid — querying by lid gets no reply (the live
  # symptom was a USync timeout). The PN→LID session addressing is handled later
  # by LidMappingFileStore.signal_address. A pn group already exposes pn ids.
  defp participant_user_jids(%{participants: parts}) do
    Enum.map(parts, fn p -> p.phone_number || p.id end)
  end

  # Our own jid, unless we are the recipient (DM to self).
  defp own_id_list(%{target_jid: target} = ctx) do
    case own_identity(ctx) do
      ^target -> []
      id -> [id]
    end
  end

  # Our identity IN THE CONVERSATION'S ADDRESSING MODE: our LID for a
  # lid-addressed target, else our PN. A stanza that mixes kinds — an `@lid`
  # target with `@s.whatsapp.net` own devices — is rejected with
  # `<ack error="400">`, so replying with a LID `msg.channel` failed outright (#64).
  # Mirrors Baileys' "ADDRESSING CONSISTENCY" branch in `relayMessage`, and the
  # group path's `sender_identity/1` — this is the same rule for 1:1.
  defp own_identity(%{target_jid: jid, creds: %{me: %{id: id} = me}}) do
    lid = Map.get(me, :lid)
    if is_binary(lid) and JID.lid_user?(jid), do: lid, else: id
  end

  defp usync_devices(ctx, users) do
    # USync is a user→devices lookup: the <user jid> must be the bare user jid,
    # never device-suffixed (our own me.id carries our companion device, e.g.
    # :29). A device-suffixed jid makes the server drop the whole query with no
    # reply → timeout. `USync.with_user/2` also normalizes now (#49), but keep it
    # here: the `uniq` below has to run on the NORMALIZED forms, or two devices of
    # one user survive as two query entries.
    normalized = users |> Enum.map(&JID.jid_normalized_user/1) |> Enum.uniq()

    query =
      Enum.reduce(normalized, USync.with_context(USync.new(), "message"), fn user, q ->
        USync.with_user(q, %{id: user})
      end)
      |> USync.with_protocol(:devices)
      |> USync.with_protocol(:lid)

    {:ok, iq} = USync.build_iq(query)

    case Connection.query_iq(ctx.cm, iq) do
      {:ok, reply} -> {:ok, parse_devices(ctx, reply)}
      {:error, reason} -> {:error, {:usync, reason}}
    end
  end

  defp parse_devices(ctx, reply) do
    query = USync.new() |> USync.with_protocol(:devices) |> USync.with_protocol(:lid)

    case USync.parse_result(query, reply) do
      %{list: list} ->
        store_lid_mappings(ctx, list)
        me = ctx.creds.me
        # 1:1 send keeps device 0 (the recipient's primary).
        devices = USync.Devices.extract(list, me.id, Map.get(me, :lid), _exclude_zero? = false)
        cache_device_lists(ctx, devices)
        devices

      nil ->
        # No <list> in the reply — nothing resolved. Don't fabricate a device;
        # resolve_devices turns an empty set into a :not_on_whatsapp error.
        []
    end
  end

  # Does the resolved device set include at least one device that is NOT us? A
  # number that isn't on WhatsApp resolves to only our own devices (or none).
  defp recipient_devices?(ctx, devices) do
    me = ctx.creds.me
    mine = [me[:id], me[:lid]] |> Enum.reject(&is_nil/1) |> Enum.map(&JID.jid_normalized_user/1)

    Enum.any?(devices, fn %{jid: jid} ->
      JID.jid_normalized_user(jid) not in mine
    end)
  end

  defp refresh_retry_session(%{retry: %{keys: %Node{} = node}} = ctx) do
    case SessionInjector.inject_retry(node, ctx.creds, ctx.conn, ctx.instance_id) do
      1 -> :ok
      0 -> {:error, {:refresh_session, :invalid_retry_keys}}
    end
  end

  # Snapshot the open session before the IQ. The custodian compares its
  # identity under the same lock that installs the replacement.
  defp refresh_retry_session(%{retry: %{requester: jid, count: count}} = ctx) when count >= 2 do
    addr = LidMappingFileStore.signal_address(ctx.conn, jid)

    with {:ok, record} <- SessionCustodian.record(ctx.instance_id, ctx.conn, addr),
         session = record && SessionRecord.get_open_session(record),
         expected = session && session.index_info.base_key,
         {:ok, reply} <- fetch_bundles(ctx, [jid]) do
      case SessionInjector.refresh(reply, ctx.creds, ctx.conn, ctx.instance_id, addr, expected) do
        :ok -> :ok
        {:skipped, :session_changed} -> :ok
        {:error, reason} -> {:error, {:refresh_session, reason}}
      end
    else
      {:error, {:fetch_bundles, _}} = error -> error
      {:error, reason} -> {:error, {:refresh_session, reason}}
    end
  end

  defp refresh_retry_session(_), do: :ok

  # Step 2: ensure a Signal session per device, fetching bundles for any missing.
  defp ensure_sessions(%{devices: devices} = ctx) do
    devices
    |> Enum.filter(fn %{jid: jid} -> is_nil(load_session(ctx, jid)) end)
    |> ensure_missing(ctx)
  end

  defp ensure_missing([], ctx), do: {:ok, ctx}

  defp ensure_missing(missing, ctx) do
    Logger.debug("Fetching bundles for #{length(missing)} device(s)")

    # :if_absent — a concurrent inbound pkmsg may have established the session
    # while we were fetching; the custodian re-checks and keeps the live one.
    #
    # A successful IQ round-trip does not guarantee a bundle for every jid: the
    # reply can omit one (not on WhatsApp, lid/pn mismatch), leaving that session
    # still missing. Re-check after injection and fail the pipe cleanly rather
    # than proceeding into encrypt/1 and crashing on {:error, :no_session}.
    with {:ok, reply} <- fetch_bundles(ctx, Enum.map(missing, & &1.jid)),
         _injected =
           SessionInjector.inject(reply, ctx.creds, ctx.conn, ctx.instance_id, :if_absent),
         [] <- Enum.filter(missing, fn %{jid: jid} -> is_nil(load_session(ctx, jid)) end) do
      {:ok, ctx}
    else
      {:error, _} = err ->
        err

      still_missing ->
        {:error, {:ensure_sessions, {:no_bundle, Enum.map(still_missing, & &1.jid)}}}
    end
  end

  defp fetch_bundles(ctx, jids) do
    # Fetch keyed by LID when the user is lid-mapped (Baileys wireJids): the
    # server doesn't answer a PN bundle request for a lid-mapped user.
    wire = jids |> Enum.map(&LidMappingFileStore.wire_jid(ctx.conn, &1)) |> Enum.uniq()

    case Connection.query_iq(ctx.cm, bundle_iq(wire)) do
      {:ok, reply} -> {:ok, reply}
      {:error, reason} -> {:error, {:fetch_bundles, reason}}
    end
  end

  @doc false
  # The prekey-bundle fetch `<iq xmlns=encrypt type=get><key><user jid/>…`.
  # Public only for the wire-shape goldens.
  @spec bundle_iq([String.t()]) :: Node.t()
  def bundle_iq(wire_jids) do
    users =
      Enum.map(wire_jids, fn jid -> %Node{tag: "user", attrs: %{"jid" => jid}, content: nil} end)

    %Node{
      tag: "iq",
      attrs: [{"xmlns", "encrypt"}, {"type", "get"}, {"to", Constants.s_whatsapp_net()}],
      content: [%Node{tag: "key", attrs: %{}, content: users}]
    }
  end

  # Step 3 (DM): encrypt per device — own companion devices get a DSM-wrapped
  # copy, the recipient's devices the plain message — advancing each ratchet.
  defp encrypt(%{kind: :dm, devices: devices, message: message, target_jid: jid} = ctx) do
    plaintext = MessageEncoder.encode(message)
    dsm_plaintext = MessageEncoder.encode(device_sent_message(message, jid))

    participants =
      Enum.map(devices, fn device ->
        bytes = if own_device?(device, ctx.creds.me), do: dsm_plaintext, else: plaintext
        encrypt_for_device(ctx, device, bytes)
      end)

    {:ok, %{ctx | participants: participants}}
  end

  # A group retry carries the original content and the current
  # sender-key distribution in one device-encrypted copy. Do not advance the
  # shared group chain or fan out a second message to other members.
  defp encrypt(%{kind: :group, retry: %{requester: jid}, devices: [device]} = ctx)
       when is_binary(jid) do
    {_, skdm} = group_distribution(ctx)
    distribution = skdm_message(ctx.target_jid, skdm).senderKeyDistributionMessage
    plaintext = MessageEncoder.encode(%{ctx.message | senderKeyDistributionMessage: distribution})
    {:ok, %{ctx | participants: [encrypt_for_device(ctx, device, plaintext)]}}
  end

  # Step 3 (group): encrypt the message ONCE with our sender key (skmsg), and
  # distribute our sender-key-distribution-message (SKDM) to every participant
  # device as a per-device pkmsg so they can decrypt the skmsg. First send to a
  # group distributes keys to everyone; we redistribute on every send for now.
  defp encrypt(%{kind: kind, message: message} = ctx) when kind in [:group, :status] do
    {sender_name, skdm} = group_distribution(ctx)

    {:ok, skmsg} =
      SessionCustodian.group_encrypt(
        ctx.instance_id,
        ctx.conn,
        sender_name,
        MessageEncoder.encode(message)
      )

    # The SKDM-only message, encrypted per device (the dm path). It carries no
    # text — members read the body from the group skmsg; this pkmsg only delivers
    # our sender key (Baileys senderKeyMsg).
    skdm_plaintext = MessageEncoder.encode(skdm_message(ctx.target_jid, skdm))

    # Hosted devices (Cloud API businesses) never receive our sender key, as in
    # Baileys: Meta's hosting does not take a sender-key distribution from us.
    participants =
      ctx.devices
      |> Enum.reject(&hosted_device?/1)
      |> Enum.map(&encrypt_for_device(ctx, &1, skdm_plaintext))

    {:ok, %{ctx | participants: participants, skmsg: skmsg}}
  end

  defp group_distribution(ctx) do
    me_id = sender_identity(ctx)
    sender_name = SenderKeyName.from_jids(ctx.target_jid, me_id)

    # Our sender key for the group is one record → route the SKDM build + skmsg
    # encrypt through its custodian (the per-record lock).
    {:ok, skdm} =
      SessionCustodian.create_skdm(ctx.instance_id, ctx.conn, sender_name, ctx.target_jid, me_id)

    {sender_name, skdm}
  end

  # Step 4: build + relay the stanza. DM = a <participants> of per-device <enc>.
  # Group = the skmsg <enc> plus the SKDM <participants>.
  defp relay(%{participants: []} = ctx) do
    {:error, {:relay, {:no_encrypted_devices, ctx.target_jid}}}
  end

  defp relay(%{retry: %{to: to}, participants: [{_, type, ciphertext}]} = ctx) do
    stanza =
      Relay.build_message_stanza(
        ctx.msg_id,
        to,
        type,
        ciphertext,
        ctx.creds.account,
        relay_options(ctx)
      )

    Connection.relay_stanza(ctx.cm, stanza)
  end

  defp relay(%{kind: kind} = ctx) when kind in [:group, :status] do
    {:ok, stanza} =
      Relay.build_group_stanza(
        ctx.msg_id,
        ctx.target_jid,
        ctx.skmsg,
        ctx.participants,
        ctx.creds.account,
        relay_options(ctx)
      )

    # relay_stanza enqueues the frame on the socket and replies :ok (it can't know
    # delivery — that's what later receipts report). Its :ok is this stage's result.
    result = Connection.relay_stanza(ctx.cm, stanza)

    if result == :ok do
      Logger.debug(
        "Sent #{ctx.msg_id} to group #{ctx.target_jid} (#{length(ctx.participants)} device(s))"
      )
    end

    result
  end

  defp relay(ctx) do
    {:ok, stanza} =
      Relay.build_multi_device_stanza(
        ctx.msg_id,
        ctx.target_jid,
        ctx.participants,
        ctx.creds.account,
        relay_options(ctx)
      )

    result = Connection.relay_stanza(ctx.cm, stanza)

    if result == :ok do
      Logger.debug(
        "Sent #{ctx.msg_id} to #{ctx.target_jid} (#{length(ctx.participants)} device(s))"
      )
    end

    result
  end

  defp meta_children(ctx) do
    view_once =
      if MessageContent.view_once?(ctx.message),
        do: [Node.create("meta", %{"view_once" => "true"}, nil)],
        else: []

    case MessageContent.stanza_meta(ctx.message) do
      nil -> view_once
      attrs -> view_once ++ [Node.create("meta", attrs, nil)]
    end
  end

  # `type` and `mediatype` come from the message on every relay, so a resend
  # matches the first send (media without type="media" + per-<enc> mediatype is
  # rejected with 479). Explicit attrs (peer category, ...) still win.
  defp relay_options(%{retry: retry} = ctx) do
    tokens = if ctx.kind == :dm and is_nil(retry), do: tctoken_children(ctx), else: []

    [
      edit: ctx.edit_attr,
      extra_attrs:
        if(retry, do: Map.merge(stanza_attrs(ctx), retry.attrs), else: stanza_attrs(ctx)),
      enc_attrs:
        if(retry,
          do: Map.put(enc_attrs(ctx), "count", Integer.to_string(retry.count)),
          else: enc_attrs(ctx)
        ),
      extra_children: tokens ++ meta_children(ctx)
    ]
  end

  defp stanza_attrs(ctx),
    do: Map.merge(%{"type" => MessageContent.stanza_type(ctx.message)}, ctx.stanza_attrs)

  defp enc_attrs(ctx) do
    derived =
      %{}
      |> put_if("mediatype", MessageContent.media_type(ctx.message))
      |> put_if("decrypt-fail", if(hide_decrypt_fail?(ctx), do: "hide"))

    Map.merge(derived, ctx.enc_attrs)
  end

  # Recipients that can't decrypt an edit, revoke, pin, reaction or vote show
  # nothing rather than a "waiting for this message" bubble (whatsmeow).
  defp hide_decrypt_fail?(ctx) do
    ctx.edit_attr != nil or MessageContent.stanza_type(ctx.message) == "reaction" or
      MessageContent.stanza_meta(ctx.message) == %{"polltype" => "vote"}
  end

  defp put_if(map, _key, nil), do: map
  defp put_if(map, key, value), do: Map.put(map, key, value)

  # True for a plain 1:1 send — not a group, not a peer stanza
  # (PEER_DATA_OPERATION), which Baileys never attaches/issues a tctoken for
  # (server rejects 479).
  defp one_to_one?(ctx), do: ctx.kind == :dm and not peer_send?(ctx)

  # A valid token we hold for the recipient — proof they've trusted us before —
  # attached so the server doesn't reject this as an untrusted "reach out" (ack
  # error 463). See `Amarula.Protocol.Signal.TcTokenStore`.
  defp tctoken_children(ctx) do
    if one_to_one?(ctx) do
      case TcTokenStore.valid_token(ctx.conn, ctx.target_jid) do
        token when is_binary(token) -> [Node.create("tctoken", %{}, token)]
        nil -> []
      end
    else
      []
    end
  end

  # Fire-and-forget, off the send's critical path: ask the server to vouch for
  # us to the recipient, so a FUTURE send has a token to attach. Skipped for
  # peer stanzas and protocol messages (receipts/acks aren't a real "reach
  # out" — mirrors Baileys' isProtocolMsg exclusion in messages-send.ts), and
  # bucket-deduped via `should_issue_new?/2` so a burst of sends to the same
  # contact issues at most once per window.
  defp maybe_issue_tctoken(ctx) do
    if one_to_one?(ctx) and not protocol_message?(ctx.message) and
         TcTokenStore.should_issue_new?(ctx.conn, ctx.target_jid) do
      # Goes through Connection so it shares the in-flight guard with the 463
      # recovery path — `should_issue_new?/2` alone can't dedupe a burst, since
      # `sender_timestamp` is only written once the IQ round-trips.
      Connection.issue_tctoken_async(ctx.cm, ctx.target_jid)
    end

    :ok
  end

  defp protocol_message?(%Proto.Message{protocolMessage: pm}), do: not is_nil(pm)
  defp protocol_message?(_message), do: false

  # --- helpers (ported from the former Connection send path) ---

  defp store_lid_mappings(ctx, list) do
    pairs = for %{id: pn} = e <- list, lid = Map.get(e, "lid"), is_binary(lid), do: {lid, pn}

    unless pairs == [] do
      {count, newly} = LidMappingFileStore.store_mappings(ctx.conn, pairs)
      if count > 0, do: Logger.debug("Stored #{count} LID↔PN mapping(s) from USync")

      # Re-key each newly-mapped contact's existing PN session onto their LID
      # rather than renegotiating; the handler falls back to a fresh bundle fetch
      # only for contacts that had no PN session to move.
      Connection.migrate_pn_sessions(ctx.cm, newly)
      # Surface the newly-learned pairs to the consumer (:lid_mapping_update).
      Connection.notify_lid_mappings(ctx.cm, newly)
    end

    :ok
  end

  defp cache_device_lists(ctx, devices) do
    DeviceListCache.put_many(ctx.conn, Enum.group_by(devices, & &1.user))
  end

  # {device_jid, enc_type, ciphertext}. Session keyed by the LID address when a
  # mapping exists; wire <to jid> stays the PN device jid.
  defp encrypt_for_device(ctx, %{jid: device_jid}, plaintext) do
    addr = LidMappingFileStore.signal_address(ctx.conn, device_jid)
    store = SessionStore.build(ctx.creds)

    # Route the load → encrypt → store through the record's custodian (the lock).
    # The matches keep the send's let-it-crash: a missing session / cipher failure
    # is a MatchError that fails the send pipe, exactly as the raise did before.
    {:ok, enc_type, ciphertext} =
      SessionCustodian.encrypt(ctx.instance_id, ctx.conn, addr, plaintext, store)

    {device_jid, enc_type, ciphertext}
  end

  defp load_session(ctx, jid),
    do: SessionStore.load_session(ctx.conn, LidMappingFileStore.signal_address(ctx.conn, jid))

  # Compare a LID (or hosted.lid) device against our LID user and any other device
  # against our PN user (Baileys #2856 `isOwnDeviceJid` — prevents PN/LID digit
  # collisions and matches our own LID companion devices regardless of target kind).
  defp own_device?(%{user: user, server: server}, me) when server in ["lid", "hosted.lid"] do
    case Map.get(me, :lid) do
      lid when is_binary(lid) -> user == JID.decode(lid).user
      _ -> false
    end
  end

  defp own_device?(%{user: user}, me) do
    case Map.get(me, :id) do
      id when is_binary(id) -> user == JID.decode(id).user
      _ -> false
    end
  end

  defp device_sent_message(message, destination_jid) do
    %Proto.Message{
      deviceSentMessage: %Proto.Message.DeviceSentMessage{
        destinationJid: destination_jid,
        message: message
      },
      messageContextInfo: Map.get(message, :messageContextInfo)
    }
  end

  # Our sender identity for the group's sender key: LID for a lid-addressed
  # group, otherwise our PN. Must match how the group addresses us so peers find
  # our sender key under the right name.
  defp sender_identity(%{addressing_mode: :lid, creds: %{me: %{lid: lid}}}) when is_binary(lid),
    do: lid

  defp sender_identity(%{creds: %{me: %{id: id}}}), do: id

  # The per-device message that distributes our sender key — SKDM only, no body
  # (Baileys senderKeyMsg). Members read the actual text from the group skmsg.
  @doc false
  def hosted_device?(%{server: server}) when server in ["hosted", "hosted.lid"], do: true
  def hosted_device?(%{device: 99}), do: true
  def hosted_device?(_device), do: false

  defp skdm_message(group_jid, skdm) do
    %Proto.Message{
      senderKeyDistributionMessage: %Proto.Message.SenderKeyDistributionMessage{
        groupId: group_jid,
        axolotlSenderKeyDistributionMessage: skdm.serialized
      }
    }
  end
end
