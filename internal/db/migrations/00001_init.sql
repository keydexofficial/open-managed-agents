-- +goose Up

SET check_function_bodies = false;

CREATE EXTENSION IF NOT EXISTS pgcrypto WITH SCHEMA public;

-- +goose StatementBegin
CREATE FUNCTION oma_session_activity_metrics(activity_workspace uuid, activity_session uuid, activity_thread text, activity_as_of timestamp with time zone) RETURNS jsonb
    LANGUAGE sql STABLE
    AS $$
WITH scoped AS NOT MATERIALIZED (
 SELECT event.id, event.payload->>'session_thread_id' AS thread_id,
        event.event_type, event.processed_at,
        thread.status AS thread_status, thread.updated_at AS thread_updated_at,
        thread.archived_at, thread.deleted_at,
        session.status AS session_status, session.updated_at AS session_updated_at,
        session.deleted_at AS session_deleted_at
 FROM session_events AS event
 JOIN session_threads AS thread ON thread.workspace_uuid=event.workspace_uuid AND thread.session_uuid=event.session_uuid
      AND thread.external_id=event.thread_external_id
 JOIN sessions AS session ON session.uuid=event.session_uuid AND session.workspace_uuid=event.workspace_uuid
 WHERE event.workspace_uuid=activity_workspace AND event.session_uuid=activity_session
   AND event.deleted_at IS NULL
   AND event.event_type IN ('session.thread_status_running','session.thread_status_idle','session.thread_status_rescheduled','session.thread_status_terminated')
   AND event.payload->>'session_thread_id'=event.thread_external_id
), canonical AS (
 SELECT * FROM scoped WHERE activity_thread IS NULL
 UNION ALL
 SELECT * FROM scoped WHERE activity_thread IS NOT NULL AND thread_id=activity_thread
), transitions AS (
 SELECT *, lead(processed_at) OVER (PARTITION BY thread_id ORDER BY id) AS next_at
 FROM canonical
), spans AS (
 SELECT processed_at AS started_at,
        LEAST(activity_as_of, GREATEST(processed_at, LEAST(
          COALESCE(next_at,activity_as_of),
          COALESCE(session_deleted_at,activity_as_of),
          CASE WHEN session_status='terminated' THEN session_updated_at ELSE activity_as_of END,
          COALESCE(deleted_at,activity_as_of),
          CASE WHEN thread_status!='running' THEN thread_updated_at ELSE activity_as_of END))) AS finished_at
 FROM transitions
 WHERE event_type='session.thread_status_running' AND processed_at <= activity_as_of
), combined AS (
 SELECT range_agg(tstzrange(started_at,finished_at,'[)')) AS periods,
        COALESCE(sum(extract(epoch FROM finished_at-started_at)),0) AS summed
 FROM spans
), unified AS (
 SELECT COALESCE(sum(extract(epoch FROM upper(period)-lower(period))),0) AS elapsed
 FROM combined CROSS JOIN LATERAL unnest(periods) AS period
)
SELECT jsonb_build_object('active_seconds',unified.elapsed,'stats_active_seconds',combined.summed)
FROM unified CROSS JOIN combined
$$;
-- +goose StatementEnd

-- +goose StatementBegin
CREATE FUNCTION oma_session_activity_projection(activity_workspace uuid, activity_session uuid, activity_thread text, activity_as_of timestamp with time zone, activity_usage jsonb, activity_stats jsonb) RETURNS jsonb
    LANGUAGE sql STABLE
    AS $$
WITH metrics AS MATERIALIZED (
 SELECT oma_session_activity_metrics(activity_workspace,activity_session,activity_thread,activity_as_of) AS value
)
SELECT jsonb_build_object(
 'usage',COALESCE(activity_usage,'{}') || jsonb_build_object('active_seconds',value->'active_seconds'),
 'stats',COALESCE(activity_stats,'{}') || jsonb_build_object('active_seconds',value->'stats_active_seconds'))
FROM metrics
$$;
-- +goose StatementEnd

-- +goose StatementBegin
CREATE FUNCTION retire_sandbox_tool_calls() RETURNS trigger
    LANGUAGE plpgsql
    AS $$
BEGIN
 IF NEW.state IN ('stopping','stopped','failed') THEN
  UPDATE sandbox_tool_calls SET state='pending', sandbox_uuid=NULL, lease_expires_at=NULL, updated_at=NOW()
  WHERE organization_uuid=NEW.organization_uuid AND workspace_uuid=NEW.workspace_uuid AND sandbox_uuid=NEW.uuid AND state='dispatched';
  UPDATE sandbox_tool_calls SET state='lost', error_code='executor_lost', finished_at=NOW(), updated_at=NOW()
  WHERE organization_uuid=NEW.organization_uuid AND workspace_uuid=NEW.workspace_uuid AND sandbox_uuid=NEW.uuid AND state IN ('running','cancel_requested');
 END IF;
 RETURN NEW;
END;
$$;
-- +goose StatementEnd

CREATE TABLE agent_versions (
    id bigint NOT NULL,
    uuid uuid DEFAULT gen_random_uuid() NOT NULL,
    external_id text NOT NULL,
    agent_external_id text NOT NULL,
    version integer NOT NULL,
    name text NOT NULL,
    description text,
    system text,
    model jsonb NOT NULL,
    mcp_servers jsonb DEFAULT '[]'::jsonb NOT NULL,
    metadata jsonb DEFAULT '{}'::jsonb NOT NULL,
    multiagent jsonb,
    skills jsonb DEFAULT '[]'::jsonb NOT NULL,
    tools jsonb DEFAULT '[]'::jsonb NOT NULL,
    agent_created_at timestamp with time zone NOT NULL,
    agent_updated_at timestamp with time zone NOT NULL,
    archived_at timestamp with time zone,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    workspace_uuid uuid NOT NULL,
    agent_uuid uuid NOT NULL,
    CONSTRAINT agent_versions_version_positive CHECK ((version > 0))
);

ALTER TABLE agent_versions ALTER COLUMN id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME agent_versions_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);

CREATE TABLE agents (
    id bigint NOT NULL,
    uuid uuid DEFAULT gen_random_uuid() NOT NULL,
    external_id text NOT NULL,
    current_version integer DEFAULT 1 NOT NULL,
    name text NOT NULL,
    description text,
    system text,
    model jsonb NOT NULL,
    mcp_servers jsonb DEFAULT '[]'::jsonb NOT NULL,
    metadata jsonb DEFAULT '{}'::jsonb NOT NULL,
    multiagent jsonb,
    skills jsonb DEFAULT '[]'::jsonb NOT NULL,
    tools jsonb DEFAULT '[]'::jsonb NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    archived_at timestamp with time zone,
    deleted_at timestamp with time zone,
    workspace_uuid uuid NOT NULL,
    created_by_api_key_uuid uuid,
    CONSTRAINT agents_current_version_positive CHECK ((current_version > 0))
);

ALTER TABLE agents ALTER COLUMN id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME agents_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);

CREATE TABLE brain_image_attachments (
    id bigint NOT NULL,
    uuid uuid DEFAULT gen_random_uuid() NOT NULL,
    external_id text NOT NULL,
    organization_uuid uuid NOT NULL,
    workspace_uuid uuid NOT NULL,
    session_uuid uuid NOT NULL,
    sha256 text NOT NULL,
    media_type text NOT NULL,
    size_bytes bigint NOT NULL,
    bucket text NOT NULL,
    object_key text NOT NULL,
    state text DEFAULT 'pending'::text NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    attached_at timestamp with time zone,
    CONSTRAINT brain_image_attachments_state_check CHECK ((state = ANY (ARRAY['pending'::text, 'attached'::text, 'deleting'::text])))
);

ALTER TABLE brain_image_attachments ALTER COLUMN id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME brain_image_attachments_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);

CREATE TABLE builtin_skill_versions (
    id bigint NOT NULL,
    uuid uuid DEFAULT gen_random_uuid() NOT NULL,
    external_id text NOT NULL,
    skill_uuid uuid NOT NULL,
    skill_external_id text NOT NULL,
    version text NOT NULL,
    state text DEFAULT 'published'::text NOT NULL,
    name text NOT NULL,
    description text DEFAULT ''::text NOT NULL,
    directory text NOT NULL,
    s3_bucket text NOT NULL,
    s3_key text NOT NULL,
    size_bytes bigint NOT NULL,
    sha256 text NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    deleted_at timestamp with time zone,
    CONSTRAINT builtin_skill_versions_next_size_bytes_check CHECK ((size_bytes >= 0)),
    CONSTRAINT builtin_skill_versions_next_state_check CHECK ((state = ANY (ARRAY['draft'::text, 'published'::text])))
);

ALTER TABLE builtin_skill_versions ALTER COLUMN id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME builtin_skill_versions_next_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);

CREATE TABLE builtin_skills (
    id bigint NOT NULL,
    uuid uuid DEFAULT gen_random_uuid() NOT NULL,
    external_id text NOT NULL,
    display_title text NOT NULL,
    latest_version text,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    deleted_at timestamp with time zone,
    listed boolean DEFAULT true NOT NULL,
    icon_key text DEFAULT 'blocks'::text NOT NULL,
    bundled boolean DEFAULT false NOT NULL,
    bundled_version text
);

ALTER TABLE builtin_skills ALTER COLUMN id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME builtin_skills_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);

CREATE TABLE channel_access_pairings (
    id bigint NOT NULL,
    uuid uuid DEFAULT gen_random_uuid() NOT NULL,
    external_id text NOT NULL,
    channel_external_id text NOT NULL,
    kind text NOT NULL,
    target text NOT NULL,
    display_name text DEFAULT ''::text NOT NULL,
    status text DEFAULT 'pending'::text NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT channel_pairings_kind_check CHECK ((kind = ANY (ARRAY['user'::text, 'chat'::text]))),
    CONSTRAINT channel_pairings_status_check CHECK ((status = ANY (ARRAY['pending'::text, 'approved'::text, 'rejected'::text])))
);

CREATE TABLE channel_agent_settings (
    id bigint NOT NULL,
    uuid uuid DEFAULT gen_random_uuid() NOT NULL,
    organization_uuid uuid NOT NULL,
    workspace_uuid uuid NOT NULL,
    agent_external_id text NOT NULL,
    environment_external_id text NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL
);

ALTER TABLE channel_agent_settings ALTER COLUMN id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME channel_agent_settings_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);

CREATE TABLE channel_inputs (
    id bigint NOT NULL,
    uuid uuid DEFAULT gen_random_uuid() NOT NULL,
    external_id text DEFAULT ('cinp_'::text || replace((gen_random_uuid())::text, '-'::text, ''::text)) NOT NULL,
    organization_uuid uuid NOT NULL,
    workspace_uuid uuid NOT NULL,
    channel_uuid uuid NOT NULL,
    channel_type text NOT NULL,
    account_id text NOT NULL,
    message_id text NOT NULL,
    scope_key text NOT NULL,
    payload jsonb NOT NULL,
    parent_uuid uuid,
    state text DEFAULT 'received'::text NOT NULL,
    session_external_id text DEFAULT ''::text NOT NULL,
    prepared_content jsonb,
    input_event_id text DEFAULT ''::text NOT NULL,
    lease_owner text DEFAULT ''::text NOT NULL,
    lease_until timestamp with time zone DEFAULT now() NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT channel_input_state CHECK ((state = ANY (ARRAY['received'::text, 'buffering'::text, 'prepared'::text, 'accepted'::text, 'grouped'::text, 'handed_off'::text, 'command_sending'::text, 'pairing_wait'::text])))
);

ALTER TABLE channel_inputs ALTER COLUMN id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME channel_inputs_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);

CREATE TABLE channel_pairings (
    id bigint NOT NULL,
    uuid uuid DEFAULT gen_random_uuid() NOT NULL,
    external_id text NOT NULL,
    organization_uuid uuid NOT NULL,
    workspace_uuid uuid NOT NULL,
    channel_uuid uuid NOT NULL,
    channel_external_id text NOT NULL,
    scope_kind text NOT NULL,
    platform_account text NOT NULL,
    remote_id text NOT NULL,
    display_name text DEFAULT ''::text NOT NULL,
    status text DEFAULT 'pending'::text NOT NULL,
    identity_uuid uuid,
    agent_external_id text DEFAULT ''::text NOT NULL,
    agent_version integer,
    revision bigint DEFAULT 0 NOT NULL,
    pairing_code_hash text,
    pairing_code_expires_at timestamp with time zone,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT channel_scope_pairings_kind_check CHECK ((scope_kind = ANY (ARRAY['direct'::text, 'room'::text]))),
    CONSTRAINT channel_scope_pairings_status_check CHECK ((status = ANY (ARRAY['pending'::text, 'active'::text, 'unbound'::text])))
);

ALTER TABLE channel_access_pairings ALTER COLUMN id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME channel_pairings_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);

CREATE TABLE channel_user_vaults (
    id bigint NOT NULL,
    uuid uuid DEFAULT gen_random_uuid() NOT NULL,
    organization_uuid uuid NOT NULL,
    workspace_uuid uuid NOT NULL,
    channel_type text NOT NULL,
    app_id text NOT NULL,
    actor_id text NOT NULL,
    vault_uuid uuid NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    identity_uuid uuid
);

ALTER TABLE channel_user_vaults ALTER COLUMN id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME channel_personal_vaults_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);

CREATE TABLE channel_registrations (
    id bigint NOT NULL,
    uuid uuid DEFAULT gen_random_uuid() NOT NULL,
    external_id text NOT NULL,
    kind text NOT NULL,
    organization_uuid uuid NOT NULL,
    workspace_uuid uuid NOT NULL,
    channel_external_id text DEFAULT ''::text NOT NULL,
    name text DEFAULT ''::text NOT NULL,
    phase text DEFAULT 'waiting'::text NOT NULL,
    url text DEFAULT ''::text NOT NULL,
    expires_at timestamp with time zone DEFAULT now() NOT NULL,
    next_poll_at timestamp with time zone DEFAULT now() NOT NULL,
    interval_seconds integer DEFAULT 5 NOT NULL,
    domain text DEFAULT 'feishu'::text NOT NULL,
    owner text DEFAULT ''::text NOT NULL,
    heartbeat_at timestamp with time zone DEFAULT now() NOT NULL,
    device_code_envelope jsonb,
    app_id text DEFAULT ''::text NOT NULL,
    app_secret_envelope jsonb,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT channel_registrations_domain_check CHECK ((domain = ANY (ARRAY['feishu'::text, 'lark'::text]))),
    CONSTRAINT channel_registrations_kind_check CHECK ((kind = ANY (ARRAY['authorization'::text, 'qr'::text]))),
    CONSTRAINT channel_registrations_phase_check CHECK ((phase = ANY (ARRAY['waiting'::text, 'bound'::text, 'expired'::text, 'denied'::text, 'unknown'::text])))
);

ALTER TABLE channel_registrations ALTER COLUMN id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME channel_registrations_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);

CREATE TABLE channel_reply_deliveries (
    id bigint NOT NULL,
    uuid uuid NOT NULL,
    external_id text NOT NULL,
    channel_uuid uuid NOT NULL,
    channel_external_id text NOT NULL,
    channel_type text NOT NULL,
    account_id text NOT NULL,
    input_event_id text NOT NULL,
    session_external_id text NOT NULL,
    scope_key text NOT NULL,
    message_id text NOT NULL,
    chat_id text NOT NULL,
    chat_type text NOT NULL,
    actor_id text NOT NULL,
    root_id text DEFAULT ''::text NOT NULL,
    thread_id text DEFAULT ''::text NOT NULL,
    reply_message_id text DEFAULT ''::text NOT NULL,
    include_thinking boolean NOT NULL,
    include_tool_calls boolean NOT NULL,
    artifact_delivery jsonb DEFAULT '{}'::jsonb NOT NULL,
    state text DEFAULT 'pending'::text NOT NULL,
    lease_owner text DEFAULT ''::text NOT NULL,
    lease_until timestamp with time zone DEFAULT now() NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT channel_reply_delivery_rebuilt_state CHECK ((state = ANY (ARRAY['pending'::text, 'sending'::text, 'sent'::text, 'completed'::text, 'unconfirmed'::text])))
);

ALTER TABLE channel_reply_deliveries ALTER COLUMN id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME channel_reply_deliveries_rebuilt_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);

ALTER TABLE channel_pairings ALTER COLUMN id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME channel_scope_pairings_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);

CREATE TABLE channel_sessions (
    id bigint NOT NULL,
    uuid uuid DEFAULT gen_random_uuid() NOT NULL,
    channel_external_id text NOT NULL,
    scope_key text NOT NULL,
    session_external_id text NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL
);

ALTER TABLE channel_sessions ALTER COLUMN id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME channel_sessions_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);

CREATE TABLE channel_workspace_credentials (
    id bigint NOT NULL,
    uuid uuid DEFAULT gen_random_uuid() NOT NULL,
    external_id text NOT NULL,
    organization_uuid uuid NOT NULL,
    workspace_uuid uuid NOT NULL,
    api_key_uuid uuid NOT NULL,
    envelope jsonb NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL
);

ALTER TABLE channel_workspace_credentials ALTER COLUMN id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME channel_workspace_credentials_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);

CREATE TABLE channels (
    id bigint NOT NULL,
    uuid uuid DEFAULT gen_random_uuid() NOT NULL,
    external_id text NOT NULL,
    organization_uuid uuid NOT NULL,
    workspace_uuid uuid NOT NULL,
    agent_external_id text NOT NULL,
    name text NOT NULL,
    channel_type text DEFAULT 'feishu'::text NOT NULL,
    mode text NOT NULL,
    enabled boolean DEFAULT true NOT NULL,
    binding_status text DEFAULT 'unbound'::text NOT NULL,
    app_id text DEFAULT ''::text NOT NULL,
    app_secret_envelope jsonb,
    include_thinking boolean DEFAULT false NOT NULL,
    include_tool_calls boolean DEFAULT false NOT NULL,
    reply_in_thread boolean DEFAULT false NOT NULL,
    deleted_at timestamp with time zone,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    mounts jsonb DEFAULT '{}'::jsonb NOT NULL,
    git_token_envelope jsonb,
    identity_resolution_mode text,
    identity_uuid uuid,
    execution_revision bigint DEFAULT 1 NOT NULL,
    connection_status text DEFAULT 'unknown'::text NOT NULL,
    entry_closed boolean DEFAULT false NOT NULL,
    CONSTRAINT channels_binding_status_check CHECK ((binding_status = ANY (ARRAY['unbound'::text, 'bound'::text, 'expired'::text]))),
    CONSTRAINT channels_connection_status_check CHECK ((connection_status = ANY (ARRAY['unknown'::text, 'healthy'::text, 'disconnected'::text]))),
    CONSTRAINT channels_identity_resolution_mode_check CHECK ((identity_resolution_mode = ANY (ARRAY['fixed'::text, 'pairing'::text]))),
    CONSTRAINT channels_mode_check CHECK ((mode = ANY (ARRAY['open'::text, 'pairing'::text])))
);

ALTER TABLE channels ALTER COLUMN id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME channels_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);

CREATE TABLE code_session_internal_events (
    id bigint NOT NULL,
    uuid uuid DEFAULT gen_random_uuid() NOT NULL,
    external_id text NOT NULL,
    code_session_external_id text NOT NULL,
    sequence_num bigint NOT NULL,
    event_type text NOT NULL,
    payload_uuid text NOT NULL,
    agent_id text,
    is_compaction boolean DEFAULT false NOT NULL,
    payload jsonb NOT NULL,
    payload_hash text NOT NULL,
    idempotency_key text DEFAULT ''::text NOT NULL,
    event_metadata jsonb,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    deleted_at timestamp with time zone,
    organization_uuid uuid NOT NULL,
    workspace_uuid uuid NOT NULL,
    code_session_uuid uuid NOT NULL,
    payload_blob_uuid uuid
);

ALTER TABLE code_session_internal_events ALTER COLUMN id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME code_session_internal_events_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);

CREATE TABLE code_sessions (
    id bigint NOT NULL,
    uuid uuid DEFAULT gen_random_uuid() NOT NULL,
    external_id text NOT NULL,
    session_external_id text NOT NULL,
    environment_external_id text NOT NULL,
    work_dir text DEFAULT ''::text NOT NULL,
    permission_mode text DEFAULT ''::text NOT NULL,
    model text DEFAULT ''::text NOT NULL,
    status text DEFAULT 'active'::text NOT NULL,
    metadata jsonb DEFAULT '{}'::jsonb NOT NULL,
    connection_status text DEFAULT 'disconnected'::text NOT NULL,
    last_worker_connected_at timestamp with time zone,
    last_worker_activity_at timestamp with time zone,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    deleted_at timestamp with time zone,
    current_worker_epoch bigint DEFAULT 0 NOT NULL,
    worker_lease_expires_at timestamp with time zone,
    worker_registered_at timestamp with time zone,
    worker_last_heartbeat_at timestamp with time zone,
    worker_token_session_id text,
    worker_binding jsonb DEFAULT '{}'::jsonb NOT NULL,
    worker_status text DEFAULT 'idle'::text NOT NULL,
    worker_external_metadata jsonb DEFAULT '{}'::jsonb NOT NULL,
    worker_requires_action_details jsonb,
    last_internal_sequence_num bigint DEFAULT 0 NOT NULL,
    oauth_access_token_hash text,
    organization_uuid uuid NOT NULL,
    workspace_uuid uuid NOT NULL,
    session_uuid uuid NOT NULL,
    environment_uuid uuid NOT NULL,
    idle_since timestamp with time zone,
    worker_turn_started boolean DEFAULT false NOT NULL,
    worker_claim_requested_at timestamp with time zone,
    worker_claimed_by text,
    worker_claim_expires_at timestamp with time zone,
    worker_claim_attempts integer DEFAULT 0 NOT NULL,
    worker_claim_trace_parent text,
    port_last_access_at timestamp with time zone,
    CONSTRAINT code_sessions_worker_status_check CHECK ((worker_status = ANY (ARRAY['idle'::text, 'running'::text, 'requires_action'::text])))
);

ALTER TABLE code_sessions ALTER COLUMN id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME code_sessions_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);

CREATE TABLE console_api_keys (
    id bigint NOT NULL,
    uuid uuid DEFAULT gen_random_uuid() NOT NULL,
    external_id text NOT NULL,
    workspace_display_id text DEFAULT 'default'::text NOT NULL,
    name text NOT NULL,
    key_prefix text NOT NULL,
    key_suffix text NOT NULL,
    key_hash text NOT NULL,
    status text DEFAULT 'active'::text NOT NULL,
    last_used_at timestamp with time zone,
    expires_at timestamp with time zone,
    archived_at timestamp with time zone,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    organization_uuid uuid NOT NULL,
    workspace_uuid uuid NOT NULL,
    api_key_ref_uuid uuid NOT NULL,
    created_by_user_ref_uuid uuid
);

ALTER TABLE console_api_keys ALTER COLUMN id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME console_api_keys_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);

CREATE TABLE deployment_runs (
    id bigint NOT NULL,
    uuid uuid DEFAULT gen_random_uuid() NOT NULL,
    external_id text NOT NULL,
    deployment_external_id text NOT NULL,
    agent_external_id text NOT NULL,
    agent_version integer NOT NULL,
    agent_snapshot jsonb NOT NULL,
    session_external_id text,
    error jsonb,
    trigger_type text NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    deleted_at timestamp with time zone,
    organization_uuid uuid NOT NULL,
    workspace_uuid uuid NOT NULL,
    created_by_api_key_uuid uuid,
    deployment_uuid uuid NOT NULL,
    agent_uuid uuid NOT NULL,
    scheduled_at timestamp with time zone,
    CONSTRAINT deployment_runs_agent_version_positive CHECK ((agent_version > 0)),
    CONSTRAINT deployment_runs_result_check CHECK (((session_external_id IS NULL) <> (error IS NULL))),
    CONSTRAINT deployment_runs_scheduled_at_check CHECK ((((trigger_type = 'schedule'::text) AND (scheduled_at IS NOT NULL)) OR ((trigger_type <> 'schedule'::text) AND (scheduled_at IS NULL)))),
    CONSTRAINT deployment_runs_trigger_type_check CHECK ((trigger_type = ANY (ARRAY['manual'::text, 'schedule'::text])))
);

ALTER TABLE deployment_runs ALTER COLUMN id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME deployment_runs_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);

CREATE TABLE deployments (
    id bigint NOT NULL,
    uuid uuid DEFAULT gen_random_uuid() NOT NULL,
    external_id text NOT NULL,
    environment_external_id text NOT NULL,
    agent_external_id text NOT NULL,
    agent_version integer NOT NULL,
    agent_snapshot jsonb NOT NULL,
    name text NOT NULL,
    description text,
    metadata jsonb DEFAULT '{}'::jsonb NOT NULL,
    initial_events jsonb DEFAULT '[]'::jsonb NOT NULL,
    resources jsonb DEFAULT '[]'::jsonb NOT NULL,
    resource_secrets jsonb DEFAULT '{}'::jsonb NOT NULL,
    vault_ids jsonb DEFAULT '[]'::jsonb NOT NULL,
    schedule jsonb,
    last_run_at timestamp with time zone,
    status text DEFAULT 'active'::text NOT NULL,
    paused_reason jsonb,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    archived_at timestamp with time zone,
    deleted_at timestamp with time zone,
    organization_uuid uuid NOT NULL,
    workspace_uuid uuid NOT NULL,
    created_by_api_key_uuid uuid,
    environment_uuid uuid NOT NULL,
    agent_uuid uuid NOT NULL,
    budget jsonb,
    CONSTRAINT deployments_agent_version_positive CHECK ((agent_version > 0)),
    CONSTRAINT deployments_status_check CHECK ((status = ANY (ARRAY['active'::text, 'paused'::text])))
);

ALTER TABLE deployments ALTER COLUMN id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME deployments_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);

CREATE TABLE env_oauth_flows (
    id bigint NOT NULL,
    uuid uuid DEFAULT gen_random_uuid() NOT NULL,
    external_id text NOT NULL,
    organization_uuid uuid NOT NULL,
    workspace_uuid uuid NOT NULL,
    vault_uuid uuid NOT NULL,
    vault_external_id text NOT NULL,
    provider_key text NOT NULL,
    secret_name text NOT NULL,
    display_name text DEFAULT ''::text NOT NULL,
    redirect_url text NOT NULL,
    authorize_endpoint text NOT NULL,
    token_endpoint text NOT NULL,
    scope text DEFAULT ''::text NOT NULL,
    token_endpoint_auth_method text NOT NULL,
    token_endpoint_encoding text NOT NULL,
    networking_type text NOT NULL,
    allowed_hosts jsonb DEFAULT '[]'::jsonb NOT NULL,
    status text NOT NULL,
    error_code text DEFAULT ''::text NOT NULL,
    credential_external_id text DEFAULT ''::text NOT NULL,
    created_by_api_key_uuid uuid,
    expires_at timestamp with time zone NOT NULL,
    completed_at timestamp with time zone,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    client_id_envelope jsonb,
    code_verifier_envelope jsonb,
    provider_version bigint DEFAULT 0 NOT NULL,
    continuation jsonb,
    CONSTRAINT env_oauth_flow_continuation_check CHECK (((continuation IS NULL) OR (jsonb_typeof(continuation) = 'object'::text))),
    CONSTRAINT env_oauth_flows_client_id_envelope_check CHECK (((client_id_envelope IS NULL) OR (((jsonb_typeof(client_id_envelope) = 'object'::text) AND (client_id_envelope ?& ARRAY['ciphertext'::text, 'nonce'::text, 'wrapped_dek'::text, 'format_version'::text, 'key_provider'::text, 'key_version'::text]) AND (jsonb_typeof((client_id_envelope -> 'ciphertext'::text)) = 'string'::text) AND (length((client_id_envelope ->> 'ciphertext'::text)) > 0) AND (jsonb_typeof((client_id_envelope -> 'nonce'::text)) = 'string'::text) AND (length((client_id_envelope ->> 'nonce'::text)) > 0) AND (jsonb_typeof((client_id_envelope -> 'wrapped_dek'::text)) = 'string'::text) AND (length((client_id_envelope ->> 'wrapped_dek'::text)) > 0) AND (jsonb_typeof((client_id_envelope -> 'format_version'::text)) = 'number'::text) AND ((client_id_envelope ->> 'format_version'::text) = '1'::text) AND (jsonb_typeof((client_id_envelope -> 'key_provider'::text)) = 'string'::text) AND (length((client_id_envelope ->> 'key_provider'::text)) > 0) AND (jsonb_typeof((client_id_envelope -> 'key_version'::text)) = 'number'::text) AND (((client_id_envelope ->> 'key_version'::text))::bigint > 0)) IS TRUE))),
    CONSTRAINT env_oauth_flows_client_snapshot_check CHECK ((((provider_key = 'builtin:feishu'::text) AND (client_id_envelope IS NULL)) OR ((provider_key <> 'builtin:feishu'::text) AND ((client_id_envelope IS NOT NULL) OR (status = ANY (ARRAY['completed'::text, 'failed'::text, 'expired'::text])))))),
    CONSTRAINT env_oauth_flows_code_verifier_envelope_check CHECK (((code_verifier_envelope IS NULL) OR (((jsonb_typeof(code_verifier_envelope) = 'object'::text) AND (code_verifier_envelope ?& ARRAY['ciphertext'::text, 'nonce'::text, 'wrapped_dek'::text, 'format_version'::text, 'key_provider'::text, 'key_version'::text]) AND (jsonb_typeof((code_verifier_envelope -> 'ciphertext'::text)) = 'string'::text) AND (length((code_verifier_envelope ->> 'ciphertext'::text)) > 0) AND (jsonb_typeof((code_verifier_envelope -> 'nonce'::text)) = 'string'::text) AND (length((code_verifier_envelope ->> 'nonce'::text)) > 0) AND (jsonb_typeof((code_verifier_envelope -> 'wrapped_dek'::text)) = 'string'::text) AND (length((code_verifier_envelope ->> 'wrapped_dek'::text)) > 0) AND (jsonb_typeof((code_verifier_envelope -> 'format_version'::text)) = 'number'::text) AND ((code_verifier_envelope ->> 'format_version'::text) = '1'::text) AND (jsonb_typeof((code_verifier_envelope -> 'key_provider'::text)) = 'string'::text) AND (length((code_verifier_envelope ->> 'key_provider'::text)) > 0) AND (jsonb_typeof((code_verifier_envelope -> 'key_version'::text)) = 'number'::text) AND (((code_verifier_envelope ->> 'key_version'::text))::bigint > 0)) IS TRUE))),
    CONSTRAINT env_oauth_flows_networking_type_check CHECK ((networking_type = ANY (ARRAY['limited'::text, 'unrestricted'::text]))),
    CONSTRAINT env_oauth_flows_status_check CHECK ((status = ANY (ARRAY['pending'::text, 'processing'::text, 'completed'::text, 'failed'::text, 'expired'::text])))
);

ALTER TABLE env_oauth_flows ALTER COLUMN id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME env_oauth_flows_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);

CREATE TABLE environment_keys (
    id bigint NOT NULL,
    uuid uuid DEFAULT gen_random_uuid() NOT NULL,
    external_id text NOT NULL,
    environment_external_id text NOT NULL,
    key_hash text NOT NULL,
    status text DEFAULT 'active'::text NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    last_used_at timestamp with time zone,
    organization_uuid uuid NOT NULL,
    workspace_uuid uuid NOT NULL,
    environment_uuid uuid NOT NULL,
    CONSTRAINT environment_keys_status_check CHECK ((status = ANY (ARRAY['active'::text, 'revoked'::text])))
);

ALTER TABLE environment_keys ALTER COLUMN id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME environment_keys_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);

CREATE TABLE environment_sandboxes (
    id bigint NOT NULL,
    uuid uuid DEFAULT gen_random_uuid() NOT NULL,
    external_id text NOT NULL,
    environment_external_id text NOT NULL,
    work_external_id text,
    provider text DEFAULT 'e2b'::text NOT NULL,
    template text NOT NULL,
    provider_sandbox_id text,
    state text DEFAULT 'creating'::text NOT NULL,
    metadata jsonb DEFAULT '{}'::jsonb NOT NULL,
    last_error text,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    stopped_at timestamp with time zone,
    organization_uuid uuid NOT NULL,
    workspace_uuid uuid NOT NULL,
    environment_uuid uuid NOT NULL,
    work_uuid uuid,
    stop_reason text,
    tool_call_ready_at timestamp with time zone,
    CONSTRAINT environment_sandboxes_provider_check CHECK ((provider = 'e2b'::text)),
    CONSTRAINT environment_sandboxes_state_check CHECK ((state = ANY (ARRAY['creating'::text, 'running'::text, 'stopping'::text, 'stopped'::text, 'failed'::text])))
);

ALTER TABLE environment_sandboxes ALTER COLUMN id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME environment_sandboxes_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);

CREATE TABLE environment_work (
    id bigint NOT NULL,
    uuid uuid DEFAULT gen_random_uuid() NOT NULL,
    external_id text NOT NULL,
    environment_external_id text NOT NULL,
    metadata jsonb DEFAULT '{}'::jsonb NOT NULL,
    secret text,
    state text DEFAULT 'queued'::text NOT NULL,
    claimed_by_worker_id text,
    claim_expires_at timestamp with time zone,
    acknowledged_at timestamp with time zone,
    started_at timestamp with time zone,
    latest_heartbeat_at timestamp with time zone,
    heartbeat_ttl_seconds integer,
    stop_requested_at timestamp with time zone,
    stopped_at timestamp with time zone,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    deleted_at timestamp with time zone,
    organization_uuid uuid NOT NULL,
    workspace_uuid uuid NOT NULL,
    environment_uuid uuid NOT NULL,
    session_uuid uuid NOT NULL,
    queued_at timestamp with time zone,
    trace_parent text,
    CONSTRAINT environment_work_heartbeat_ttl_positive CHECK (((heartbeat_ttl_seconds IS NULL) OR (heartbeat_ttl_seconds > 0))),
    CONSTRAINT environment_work_state_check CHECK ((state = ANY (ARRAY['queued'::text, 'starting'::text, 'active'::text, 'stopping'::text, 'stopped'::text])))
);

ALTER TABLE environment_work ALTER COLUMN id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME environment_work_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);

CREATE TABLE environment_worker_polls (
    id bigint NOT NULL,
    uuid uuid DEFAULT gen_random_uuid() NOT NULL,
    environment_external_id text NOT NULL,
    worker_id text NOT NULL,
    last_poll_at timestamp with time zone DEFAULT now() NOT NULL,
    organization_uuid uuid NOT NULL,
    workspace_uuid uuid NOT NULL,
    environment_uuid uuid NOT NULL
);

ALTER TABLE environment_worker_polls ALTER COLUMN id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME environment_worker_polls_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);

CREATE TABLE environments (
    id bigint NOT NULL,
    uuid uuid DEFAULT gen_random_uuid() NOT NULL,
    external_id text NOT NULL,
    name text NOT NULL,
    description text DEFAULT ''::text NOT NULL,
    config jsonb DEFAULT '{}'::jsonb NOT NULL,
    metadata jsonb DEFAULT '{}'::jsonb NOT NULL,
    scope text,
    provider text DEFAULT 'e2b'::text NOT NULL,
    resolved_template text DEFAULT 'managed-agent-sandbox'::text NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    archived_at timestamp with time zone,
    deleted_at timestamp with time zone,
    organization_uuid uuid NOT NULL,
    workspace_uuid uuid NOT NULL,
    created_by_api_key_uuid uuid,
    build_job_id bigint,
    CONSTRAINT environments_provider_check CHECK ((provider = 'e2b'::text)),
    CONSTRAINT environments_scope_check CHECK (((scope IS NULL) OR (scope = ANY (ARRAY['organization'::text, 'account'::text]))))
);

ALTER TABLE environments ALTER COLUMN id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME environments_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);

CREATE TABLE evaluation_cases (
    id bigint NOT NULL,
    uuid uuid DEFAULT gen_random_uuid() NOT NULL,
    external_id text NOT NULL,
    organization_uuid uuid NOT NULL,
    workspace_uuid uuid NOT NULL,
    dataset_uuid uuid NOT NULL,
    version_uuid uuid NOT NULL,
    "position" integer NOT NULL,
    query text NOT NULL,
    expected_answer text DEFAULT ''::text NOT NULL,
    expected_tool_trace jsonb,
    source_session_id text DEFAULT ''::text NOT NULL,
    polarity text DEFAULT ''::text NOT NULL,
    acceptance text DEFAULT ''::text NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    deleted_at timestamp with time zone,
    inputs jsonb DEFAULT '[]'::jsonb NOT NULL,
    origin text DEFAULT ''::text NOT NULL,
    CONSTRAINT evaluation_cases_has_input CHECK (((jsonb_typeof(inputs) = 'array'::text) AND ((char_length(query) > 0) OR (jsonb_array_length(inputs) > 0)))),
    CONSTRAINT evaluation_cases_polarity_check CHECK ((polarity = ANY (ARRAY[''::text, 'positive'::text, 'negative'::text]))),
    CONSTRAINT evaluation_cases_position_check CHECK (("position" >= 1))
);

ALTER TABLE evaluation_cases ALTER COLUMN id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME evaluation_cases_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);

CREATE TABLE evaluation_dataset_versions (
    id bigint NOT NULL,
    uuid uuid DEFAULT gen_random_uuid() NOT NULL,
    external_id text NOT NULL,
    organization_uuid uuid NOT NULL,
    workspace_uuid uuid NOT NULL,
    dataset_uuid uuid NOT NULL,
    version integer NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT evaluation_dataset_versions_version_check CHECK ((version >= 1))
);

ALTER TABLE evaluation_dataset_versions ALTER COLUMN id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME evaluation_dataset_versions_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);

CREATE TABLE evaluation_datasets (
    id bigint NOT NULL,
    uuid uuid DEFAULT gen_random_uuid() NOT NULL,
    external_id text NOT NULL,
    organization_uuid uuid NOT NULL,
    workspace_uuid uuid NOT NULL,
    name text NOT NULL,
    description text DEFAULT ''::text NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    deleted_at timestamp with time zone
);

ALTER TABLE evaluation_datasets ALTER COLUMN id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME evaluation_datasets_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);

CREATE TABLE evaluation_rubric_versions (
    id bigint NOT NULL,
    uuid uuid DEFAULT gen_random_uuid() NOT NULL,
    external_id text NOT NULL,
    organization_uuid uuid NOT NULL,
    workspace_uuid uuid NOT NULL,
    rubric_uuid uuid NOT NULL,
    version integer NOT NULL,
    body text NOT NULL,
    pass_score integer NOT NULL,
    model text DEFAULT ''::text NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT evaluation_rubric_versions_pass_score_check CHECK (((pass_score >= 0) AND (pass_score <= 100))),
    CONSTRAINT evaluation_rubric_versions_version_check CHECK ((version >= 1))
);

ALTER TABLE evaluation_rubric_versions ALTER COLUMN id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME evaluation_rubric_versions_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);

CREATE TABLE evaluation_rubrics (
    id bigint NOT NULL,
    uuid uuid DEFAULT gen_random_uuid() NOT NULL,
    external_id text NOT NULL,
    organization_uuid uuid NOT NULL,
    workspace_uuid uuid NOT NULL,
    name text NOT NULL,
    description text DEFAULT ''::text NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    deleted_at timestamp with time zone
);

ALTER TABLE evaluation_rubrics ALTER COLUMN id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME evaluation_rubrics_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);

CREATE TABLE evaluation_task_items (
    id bigint NOT NULL,
    uuid uuid DEFAULT gen_random_uuid() NOT NULL,
    external_id text NOT NULL,
    organization_uuid uuid NOT NULL,
    workspace_uuid uuid NOT NULL,
    task_uuid uuid NOT NULL,
    task_external_id text NOT NULL,
    case_external_id text DEFAULT ''::text NOT NULL,
    round integer NOT NULL,
    "position" integer NOT NULL,
    session_external_id text DEFAULT ''::text NOT NULL,
    status text NOT NULL,
    error_message text DEFAULT ''::text NOT NULL,
    query text NOT NULL,
    expected_answer text DEFAULT ''::text NOT NULL,
    expected_tool_trace jsonb,
    acceptance text DEFAULT ''::text NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    inputs jsonb DEFAULT '[]'::jsonb NOT NULL,
    CONSTRAINT evaluation_task_items_position_check CHECK (("position" >= 1)),
    CONSTRAINT evaluation_task_items_round_check CHECK ((round >= 1)),
    CONSTRAINT evaluation_task_items_status_check CHECK ((status = ANY (ARRAY['pending'::text, 'running'::text, 'completed'::text, 'failed'::text, 'cancelled'::text])))
);

ALTER TABLE evaluation_task_items ALTER COLUMN id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME evaluation_task_items_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);

CREATE TABLE evaluation_task_scores (
    id bigint NOT NULL,
    uuid uuid DEFAULT gen_random_uuid() NOT NULL,
    external_id text NOT NULL,
    organization_uuid uuid NOT NULL,
    workspace_uuid uuid NOT NULL,
    task_uuid uuid NOT NULL,
    item_uuid uuid NOT NULL,
    status text NOT NULL,
    score double precision DEFAULT 0 NOT NULL,
    passed boolean DEFAULT false NOT NULL,
    explanation text DEFAULT ''::text NOT NULL,
    dimensions jsonb DEFAULT '[]'::jsonb NOT NULL,
    error_message text DEFAULT ''::text NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    answer text DEFAULT ''::text NOT NULL,
    judge_model text DEFAULT ''::text NOT NULL,
    judge_prompt_version text DEFAULT ''::text NOT NULL,
    judge_system text DEFAULT ''::text NOT NULL,
    judge_prompt text DEFAULT ''::text NOT NULL,
    judge_response text DEFAULT ''::text NOT NULL,
    judge_input_tokens bigint DEFAULT 0 NOT NULL,
    judge_output_tokens bigint DEFAULT 0 NOT NULL,
    CONSTRAINT evaluation_task_scores_status_check CHECK ((status = ANY (ARRAY['completed'::text, 'failed'::text])))
);

ALTER TABLE evaluation_task_scores ALTER COLUMN id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME evaluation_task_scores_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);

CREATE TABLE evaluation_tasks (
    id bigint NOT NULL,
    uuid uuid DEFAULT gen_random_uuid() NOT NULL,
    external_id text NOT NULL,
    organization_uuid uuid NOT NULL,
    workspace_uuid uuid NOT NULL,
    created_by_user_uuid uuid,
    created_by_api_key_uuid uuid,
    name text NOT NULL,
    mode text NOT NULL,
    status text NOT NULL,
    agent_external_id text NOT NULL,
    agent_version integer NOT NULL,
    environment_external_id text NOT NULL,
    dataset_external_id text NOT NULL,
    dataset_version_external_id text NOT NULL,
    rubric_external_id text NOT NULL,
    rubric_version_external_id text NOT NULL,
    pass_score integer NOT NULL,
    rubric_body text NOT NULL,
    rubric_model text DEFAULT ''::text NOT NULL,
    error_message text DEFAULT ''::text NOT NULL,
    vault_ids jsonb DEFAULT '[]'::jsonb NOT NULL,
    resources jsonb DEFAULT '[]'::jsonb NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT evaluation_tasks_agent_version_check CHECK ((agent_version >= 1)),
    CONSTRAINT evaluation_tasks_mode_check CHECK ((mode = ANY (ARRAY['evaluate'::text, 'iterate'::text]))),
    CONSTRAINT evaluation_tasks_pass_score_check CHECK (((pass_score >= 0) AND (pass_score <= 100))),
    CONSTRAINT evaluation_tasks_status_check CHECK ((status = ANY (ARRAY['pending'::text, 'running'::text, 'completed'::text, 'failed'::text, 'cancelled'::text])))
);

ALTER TABLE evaluation_tasks ALTER COLUMN id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME evaluation_tasks_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);

CREATE TABLE event_payload_blobs (
    id bigint NOT NULL,
    uuid uuid DEFAULT gen_random_uuid() NOT NULL,
    external_id text NOT NULL,
    organization_uuid uuid NOT NULL,
    workspace_uuid uuid NOT NULL,
    bucket text NOT NULL,
    object_key text NOT NULL,
    size_bytes bigint NOT NULL,
    sha256 text NOT NULL,
    state text DEFAULT 'pending'::text NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT event_payload_blobs_size_bytes_check CHECK ((size_bytes > 0)),
    CONSTRAINT event_payload_blobs_state_check CHECK ((state = ANY (ARRAY['pending'::text, 'attached'::text, 'deleting'::text])))
);

ALTER TABLE event_payload_blobs ALTER COLUMN id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME event_payload_blobs_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);

CREATE TABLE external_keys (
    id bigint NOT NULL,
    uuid uuid DEFAULT gen_random_uuid() NOT NULL,
    external_id text NOT NULL,
    display_name text NOT NULL,
    geo text DEFAULT 'us'::text NOT NULL,
    provider_config jsonb NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    deleted_at timestamp with time zone,
    organization_uuid uuid NOT NULL,
    CONSTRAINT external_keys_geo_check CHECK ((geo = 'us'::text))
);

ALTER TABLE external_keys ALTER COLUMN id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME external_keys_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);

CREATE TABLE files (
    id bigint NOT NULL,
    uuid uuid DEFAULT gen_random_uuid() NOT NULL,
    external_id text NOT NULL,
    filename text NOT NULL,
    mime_type text NOT NULL,
    size_bytes bigint NOT NULL,
    sha256 text NOT NULL,
    s3_bucket text NOT NULL,
    s3_key text NOT NULL,
    downloadable boolean DEFAULT false NOT NULL,
    scope_type text,
    scope_id text,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    deleted_at timestamp with time zone,
    workspace_uuid uuid NOT NULL,
    created_by_api_key_uuid uuid,
    detected_mime_type text,
    metadata jsonb DEFAULT '{}'::jsonb NOT NULL,
    authorization_metadata jsonb DEFAULT '{}'::jsonb NOT NULL,
    tags text[] DEFAULT ARRAY[]::text[] NOT NULL,
    md5 text,
    s3_etag text,
    s3_version_id text,
    CONSTRAINT files_size_bytes_non_negative CHECK ((size_bytes >= 0))
);

ALTER TABLE files ALTER COLUMN id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME files_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);

CREATE TABLE filestore_filesystems (
    id bigint NOT NULL,
    uuid uuid DEFAULT gen_random_uuid() NOT NULL,
    external_id text NOT NULL,
    organization_uuid uuid NOT NULL,
    workspace_uuid uuid NOT NULL,
    session_uuid uuid NOT NULL,
    code_session_uuid uuid,
    created_by_api_key_uuid uuid,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    deleted_at timestamp with time zone
);

ALTER TABLE filestore_filesystems ALTER COLUMN id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME filestore_filesystems_reordered_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);

CREATE TABLE identities (
    id bigint NOT NULL,
    uuid uuid DEFAULT gen_random_uuid() NOT NULL,
    external_id text NOT NULL,
    organization_uuid uuid NOT NULL,
    workspace_uuid uuid NOT NULL,
    namespace text DEFAULT ''::text NOT NULL,
    external_subject_id text NOT NULL,
    display_name text NOT NULL,
    enabled boolean DEFAULT true NOT NULL,
    auto_memory_store boolean DEFAULT false NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    deleted_at timestamp with time zone
);

ALTER TABLE identities ALTER COLUMN id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME identities_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);

CREATE TABLE identity_actor_links (
    id bigint NOT NULL,
    uuid uuid DEFAULT gen_random_uuid() NOT NULL,
    organization_uuid uuid NOT NULL,
    workspace_uuid uuid NOT NULL,
    channel_type text NOT NULL,
    app_id text NOT NULL,
    actor_id text NOT NULL,
    identity_uuid uuid NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    personal boolean DEFAULT false NOT NULL
);

ALTER TABLE identity_actor_links ALTER COLUMN id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME identity_actor_links_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);

CREATE TABLE identity_cleanup_runs (
    id bigint NOT NULL,
    uuid uuid DEFAULT gen_random_uuid() NOT NULL,
    external_id text NOT NULL,
    organization_uuid uuid NOT NULL,
    workspace_uuid uuid NOT NULL,
    identity_uuid uuid NOT NULL,
    state text NOT NULL,
    result jsonb DEFAULT '{}'::jsonb NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT identity_cleanup_runs_state_check CHECK ((state = ANY (ARRAY['queued'::text, 'conflict'::text, 'completed'::text, 'partial'::text])))
);

ALTER TABLE identity_cleanup_runs ALTER COLUMN id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME identity_cleanup_runs_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);

CREATE TABLE identity_configs (
    id bigint NOT NULL,
    uuid uuid DEFAULT gen_random_uuid() NOT NULL,
    external_id text NOT NULL,
    organization_uuid uuid NOT NULL,
    workspace_uuid uuid NOT NULL,
    identity_uuid uuid NOT NULL,
    agent_external_id text NOT NULL,
    revision bigint DEFAULT 1 NOT NULL,
    status text DEFAULT 'active'::text NOT NULL,
    env jsonb DEFAULT '{}'::jsonb NOT NULL,
    vault_mounts jsonb DEFAULT '[]'::jsonb NOT NULL,
    disabled_vaults jsonb DEFAULT '[]'::jsonb NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT identity_configs_status_check CHECK ((status = ANY (ARRAY['active'::text, 'archived'::text])))
);

ALTER TABLE identity_configs ALTER COLUMN id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME identity_configs_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);

CREATE TABLE jobs (
    id bigint NOT NULL,
    uuid uuid DEFAULT gen_random_uuid() NOT NULL,
    external_id text NOT NULL,
    type text NOT NULL,
    status text NOT NULL,
    payload jsonb DEFAULT '{}'::jsonb NOT NULL,
    attempts integer DEFAULT 0 NOT NULL,
    locked_by text,
    locked_until timestamp with time zone,
    run_after timestamp with time zone DEFAULT now() NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    workspace_uuid uuid NOT NULL
);

ALTER TABLE jobs ALTER COLUMN id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME jobs_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);

CREATE TABLE llm_model_prices (
    id bigint NOT NULL,
    uuid uuid DEFAULT gen_random_uuid() NOT NULL,
    external_id text DEFAULT (gen_random_uuid())::text NOT NULL,
    organization_uuid uuid NOT NULL,
    workspace_uuid uuid NOT NULL,
    provider_uuid uuid NOT NULL,
    model text NOT NULL,
    input numeric(24,12),
    output numeric(24,12),
    cache_read numeric(24,12),
    cache_write numeric(24,12),
    cache_write_5m numeric(24,12),
    cache_write_1h numeric(24,12),
    provenance jsonb DEFAULT '{}'::jsonb NOT NULL,
    version text DEFAULT (gen_random_uuid())::text NOT NULL,
    updated_by text DEFAULT ''::text NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT llm_model_prices_cache_read_check CHECK ((cache_read >= (0)::numeric)),
    CONSTRAINT llm_model_prices_cache_write_1h_check CHECK ((cache_write_1h >= (0)::numeric)),
    CONSTRAINT llm_model_prices_cache_write_5m_check CHECK ((cache_write_5m >= (0)::numeric)),
    CONSTRAINT llm_model_prices_cache_write_check CHECK ((cache_write >= (0)::numeric)),
    CONSTRAINT llm_model_prices_input_check CHECK ((input >= (0)::numeric)),
    CONSTRAINT llm_model_prices_output_check CHECK ((output >= (0)::numeric))
);

ALTER TABLE llm_model_prices ALTER COLUMN id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME llm_model_prices_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);

CREATE TABLE llm_providers (
    id bigint NOT NULL,
    uuid uuid DEFAULT gen_random_uuid() NOT NULL,
    external_id text NOT NULL,
    organization_uuid uuid NOT NULL,
    secret_workspace_uuid uuid,
    name text NOT NULL,
    base_url text NOT NULL,
    api_key_last4 text NOT NULL,
    ciphertext bytea NOT NULL,
    nonce bytea NOT NULL,
    wrapped_dek bytea NOT NULL,
    format_version integer NOT NULL,
    key_provider text NOT NULL,
    key_version bigint NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    api_backend text DEFAULT 'messages'::text NOT NULL,
    slug text NOT NULL,
    models jsonb DEFAULT '[]'::jsonb NOT NULL,
    created_by_account_uuid uuid,
    CONSTRAINT llm_providers_api_backend_check CHECK ((api_backend = ANY (ARRAY['messages'::text, 'chat_completions'::text]))),
    CONSTRAINT llm_providers_models_array CHECK ((jsonb_typeof(models) = 'array'::text)),
    CONSTRAINT llm_providers_name_length CHECK (((char_length(name) >= 1) AND (char_length(name) <= 100))),
    CONSTRAINT llm_providers_slug_format CHECK ((slug ~ '^[a-z0-9][a-z0-9._-]{0,31}$'::text))
);

ALTER TABLE llm_providers ALTER COLUMN id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME llm_providers_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);

CREATE TABLE mcp_oauth_flows (
    id bigint NOT NULL,
    uuid uuid DEFAULT gen_random_uuid() NOT NULL,
    external_id text NOT NULL,
    vault_external_id text NOT NULL,
    user_external_id text,
    platform_session_external_id text,
    mcp_server_url text NOT NULL,
    redirect_url text NOT NULL,
    display_name text NOT NULL,
    source text DEFAULT ''::text NOT NULL,
    authorization_endpoint text NOT NULL,
    token_endpoint text NOT NULL,
    registration_endpoint text,
    issuer text,
    resource text NOT NULL,
    scope text,
    client_id text NOT NULL,
    token_endpoint_auth_method text DEFAULT 'none'::text NOT NULL,
    code_challenge_method text NOT NULL,
    status text DEFAULT 'pending'::text NOT NULL,
    credential_external_id text,
    error_code text,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    expires_at timestamp with time zone NOT NULL,
    completed_at timestamp with time zone,
    organization_uuid uuid NOT NULL,
    workspace_uuid uuid NOT NULL,
    vault_uuid uuid NOT NULL,
    user_uuid uuid,
    client_credential_source text NOT NULL,
    ciphertext bytea,
    nonce bytea,
    wrapped_dek bytea,
    format_version integer,
    key_provider text,
    key_version bigint,
    continuation jsonb,
    CONSTRAINT mcp_oauth_flow_continuation_check CHECK (((continuation IS NULL) OR (jsonb_typeof(continuation) = 'object'::text))),
    CONSTRAINT mcp_oauth_flows_client_credential_source_check CHECK ((client_credential_source = ANY (ARRAY['platform'::text, 'sealed'::text]))),
    CONSTRAINT mcp_oauth_flows_status_check CHECK ((status = ANY (ARRAY['pending'::text, 'processing'::text, 'completed'::text, 'failed'::text])))
);

ALTER TABLE mcp_oauth_flows ALTER COLUMN id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME mcp_oauth_flows_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);

CREATE TABLE mcp_servers (
    id bigint NOT NULL,
    uuid uuid DEFAULT gen_random_uuid() NOT NULL,
    external_id text NOT NULL,
    organization_uuid uuid NOT NULL,
    workspace_uuid uuid NOT NULL,
    name text NOT NULL,
    transport_type text NOT NULL,
    endpoint_url text NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    deleted_at timestamp with time zone,
    CONSTRAINT mcp_servers_endpoint_url_not_empty CHECK (((octet_length(endpoint_url) >= 1) AND (octet_length(endpoint_url) <= 2048))),
    CONSTRAINT mcp_servers_name_not_empty CHECK (((length(name) >= 1) AND (length(name) <= 255))),
    CONSTRAINT mcp_servers_transport_type_check CHECK ((transport_type = 'url'::text))
);

ALTER TABLE mcp_servers ALTER COLUMN id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME mcp_servers_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);

CREATE TABLE mcp_tool_catalogs (
    id bigint NOT NULL,
    uuid uuid DEFAULT gen_random_uuid() NOT NULL,
    external_id text NOT NULL,
    transport_type text NOT NULL,
    endpoint_url text NOT NULL,
    tools jsonb NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT mcp_tool_catalogs_endpoint_url_length_check CHECK (((octet_length(endpoint_url) >= 1) AND (octet_length(endpoint_url) <= 2048))),
    CONSTRAINT mcp_tool_catalogs_tools_array_check CHECK ((jsonb_typeof(tools) = 'array'::text)),
    CONSTRAINT mcp_tool_catalogs_transport_type_check CHECK ((transport_type = 'url'::text))
);

ALTER TABLE mcp_tool_catalogs ALTER COLUMN id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME mcp_tool_catalogs_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);

CREATE TABLE mcp_tunnel_certificates (
    id bigint NOT NULL,
    uuid uuid DEFAULT gen_random_uuid() NOT NULL,
    external_id text NOT NULL,
    tunnel_external_id text NOT NULL,
    ca_certificate_pem text NOT NULL,
    fingerprint text NOT NULL,
    expires_at timestamp with time zone,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    archived_at timestamp with time zone,
    organization_uuid uuid NOT NULL,
    tunnel_uuid uuid NOT NULL
);

ALTER TABLE mcp_tunnel_certificates ALTER COLUMN id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME mcp_tunnel_certificates_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);

CREATE TABLE mcp_tunnel_token_versions (
    id bigint NOT NULL,
    uuid uuid DEFAULT gen_random_uuid() NOT NULL,
    external_id text NOT NULL,
    tunnel_uuid uuid NOT NULL,
    version bigint NOT NULL,
    token_hash bytea NOT NULL,
    ciphertext bytea,
    nonce bytea,
    wrapped_dek bytea,
    format_version integer,
    key_provider text,
    key_version bigint,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    retired_at timestamp with time zone,
    archived_at timestamp with time zone
);

ALTER TABLE mcp_tunnel_token_versions ALTER COLUMN id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME mcp_tunnel_token_versions_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);

CREATE TABLE mcp_tunnels (
    id bigint NOT NULL,
    uuid uuid DEFAULT gen_random_uuid() NOT NULL,
    external_id text NOT NULL,
    organization_uuid uuid NOT NULL,
    workspace_uuid uuid NOT NULL,
    display_name text,
    domain text NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    archived_at timestamp with time zone,
    CONSTRAINT mcp_tunnels_external_id_format_check CHECK ((external_id ~ '^tunnel_[0-9a-f]{32}$'::text))
);

ALTER TABLE mcp_tunnels ALTER COLUMN id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME mcp_tunnels_rebuilt_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);

CREATE TABLE memories (
    id bigint NOT NULL,
    uuid uuid DEFAULT gen_random_uuid() NOT NULL,
    external_id text NOT NULL,
    memory_store_external_id text NOT NULL,
    current_version_external_id text,
    path text NOT NULL,
    content_size_bytes bigint NOT NULL,
    content_sha256 text NOT NULL,
    s3_bucket text NOT NULL,
    s3_key text NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    deleted_at timestamp with time zone,
    organization_uuid uuid NOT NULL,
    workspace_uuid uuid NOT NULL,
    memory_store_uuid uuid NOT NULL,
    current_version_uuid uuid,
    CONSTRAINT memories_content_sha256_length CHECK ((char_length(content_sha256) = 64)),
    CONSTRAINT memories_content_size_non_negative CHECK ((content_size_bytes >= 0))
);

ALTER TABLE memories ALTER COLUMN id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME memories_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);

CREATE TABLE memory_stores (
    id bigint NOT NULL,
    uuid uuid DEFAULT gen_random_uuid() NOT NULL,
    external_id text NOT NULL,
    name text NOT NULL,
    description text DEFAULT ''::text NOT NULL,
    metadata jsonb DEFAULT '{}'::jsonb NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    archived_at timestamp with time zone,
    deleted_at timestamp with time zone,
    organization_uuid uuid NOT NULL,
    workspace_uuid uuid NOT NULL,
    created_by_api_key_uuid uuid,
    CONSTRAINT memory_stores_description_length CHECK ((char_length(description) <= 1024)),
    CONSTRAINT memory_stores_name_length CHECK (((char_length(name) >= 1) AND (char_length(name) <= 255)))
);

ALTER TABLE memory_stores ALTER COLUMN id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME memory_stores_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);

CREATE TABLE memory_versions (
    id bigint NOT NULL,
    uuid uuid DEFAULT gen_random_uuid() NOT NULL,
    external_id text NOT NULL,
    memory_store_external_id text NOT NULL,
    memory_external_id text NOT NULL,
    operation text NOT NULL,
    path text,
    content_size_bytes bigint,
    content_sha256 text,
    s3_bucket text,
    s3_key text,
    created_by_actor_type text NOT NULL,
    created_by_api_key_external_id text,
    created_by_session_id text,
    created_by_user_id text,
    redacted_at timestamp with time zone,
    redacted_by_actor_type text,
    redacted_by_api_key_external_id text,
    redacted_by_session_id text,
    redacted_by_user_id text,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    organization_uuid uuid NOT NULL,
    workspace_uuid uuid NOT NULL,
    memory_store_uuid uuid NOT NULL,
    memory_uuid uuid NOT NULL,
    created_by_api_key_uuid uuid,
    redacted_by_api_key_uuid uuid,
    CONSTRAINT memory_versions_content_sha256_length CHECK (((content_sha256 IS NULL) OR (char_length(content_sha256) = 64))),
    CONSTRAINT memory_versions_content_size_non_negative CHECK (((content_size_bytes IS NULL) OR (content_size_bytes >= 0))),
    CONSTRAINT memory_versions_created_actor_type_check CHECK ((created_by_actor_type = ANY (ARRAY['api_actor'::text, 'session_actor'::text, 'user_actor'::text]))),
    CONSTRAINT memory_versions_deleted_content_null CHECK (((operation <> 'deleted'::text) OR ((content_size_bytes IS NULL) AND (content_sha256 IS NULL) AND (s3_bucket IS NULL) AND (s3_key IS NULL)))),
    CONSTRAINT memory_versions_operation_check CHECK ((operation = ANY (ARRAY['created'::text, 'modified'::text, 'deleted'::text]))),
    CONSTRAINT memory_versions_redacted_actor_type_check CHECK (((redacted_by_actor_type IS NULL) OR (redacted_by_actor_type = ANY (ARRAY['api_actor'::text, 'session_actor'::text, 'user_actor'::text]))))
);

ALTER TABLE memory_versions ALTER COLUMN id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME memory_versions_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);

CREATE TABLE message_batch_requests (
    id bigint NOT NULL,
    uuid uuid DEFAULT gen_random_uuid() NOT NULL,
    external_id text NOT NULL,
    request_index integer NOT NULL,
    custom_id text NOT NULL,
    params jsonb NOT NULL,
    status text DEFAULT 'queued'::text NOT NULL,
    result jsonb,
    upstream_request_id text,
    started_at timestamp with time zone,
    completed_at timestamp with time zone,
    in_flight_worker_id text,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    workspace_uuid uuid NOT NULL,
    message_batch_uuid uuid NOT NULL,
    CONSTRAINT message_batch_requests_index_non_negative CHECK ((request_index >= 0)),
    CONSTRAINT message_batch_requests_status_check CHECK ((status = ANY (ARRAY['queued'::text, 'in_flight'::text, 'succeeded'::text, 'errored'::text, 'canceled'::text, 'expired'::text])))
);

ALTER TABLE message_batch_requests ALTER COLUMN id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME message_batch_requests_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);

CREATE TABLE message_batches (
    id bigint NOT NULL,
    uuid uuid DEFAULT gen_random_uuid() NOT NULL,
    external_id text NOT NULL,
    api_variant text NOT NULL,
    anthropic_version text DEFAULT '2023-06-01'::text NOT NULL,
    beta_headers jsonb DEFAULT '[]'::jsonb NOT NULL,
    processing_status text DEFAULT 'in_progress'::text NOT NULL,
    request_count integer NOT NULL,
    processing_count integer DEFAULT 0 NOT NULL,
    succeeded_count integer DEFAULT 0 NOT NULL,
    errored_count integer DEFAULT 0 NOT NULL,
    canceled_count integer DEFAULT 0 NOT NULL,
    expired_count integer DEFAULT 0 NOT NULL,
    results_s3_bucket text,
    results_s3_key text,
    results_size_bytes bigint,
    results_sha256 text,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    expires_at timestamp with time zone NOT NULL,
    ended_at timestamp with time zone,
    cancel_initiated_at timestamp with time zone,
    archived_at timestamp with time zone,
    deleted_at timestamp with time zone,
    last_error text,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    workspace_uuid uuid NOT NULL,
    created_by_api_key_uuid uuid,
    organization_uuid uuid NOT NULL,
    CONSTRAINT message_batches_api_variant_check CHECK ((api_variant = ANY (ARRAY['stable'::text, 'beta'::text]))),
    CONSTRAINT message_batches_counts_non_negative CHECK (((processing_count >= 0) AND (succeeded_count >= 0) AND (errored_count >= 0) AND (canceled_count >= 0) AND (expired_count >= 0))),
    CONSTRAINT message_batches_request_count_positive CHECK ((request_count > 0)),
    CONSTRAINT message_batches_results_size_non_negative CHECK (((results_size_bytes IS NULL) OR (results_size_bytes >= 0))),
    CONSTRAINT message_batches_status_check CHECK ((processing_status = ANY (ARRAY['in_progress'::text, 'canceling'::text, 'ended'::text])))
);

ALTER TABLE message_batches ALTER COLUMN id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME message_batches_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);

CREATE TABLE model_price_catalog (
    id bigint NOT NULL,
    uuid uuid DEFAULT gen_random_uuid() NOT NULL,
    external_id text DEFAULT (gen_random_uuid())::text NOT NULL,
    source text NOT NULL,
    model text NOT NULL,
    price jsonb NOT NULL,
    original jsonb NOT NULL,
    fetched_at timestamp with time zone DEFAULT now() NOT NULL
);

ALTER TABLE model_price_catalog ALTER COLUMN id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME model_price_catalog_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);

CREATE TABLE organization_invites (
    id bigint NOT NULL,
    uuid uuid DEFAULT gen_random_uuid() NOT NULL,
    external_id text NOT NULL,
    email text NOT NULL,
    role text NOT NULL,
    status text DEFAULT 'pending'::text NOT NULL,
    invited_at timestamp with time zone DEFAULT now() NOT NULL,
    expires_at timestamp with time zone NOT NULL,
    deleted_at timestamp with time zone,
    organization_uuid uuid NOT NULL,
    platform_actor_uuid uuid,
    email_delivery_status text DEFAULT 'not_queued'::text NOT NULL,
    CONSTRAINT organization_invites_email_delivery_status_check CHECK ((email_delivery_status = ANY (ARRAY['not_queued'::text, 'pending'::text, 'sending'::text, 'sent'::text, 'failed'::text, 'cancelled'::text]))),
    CONSTRAINT organization_invites_role_check CHECK ((role = ANY (ARRAY['user'::text, 'admin'::text]))),
    CONSTRAINT organization_invites_status_check CHECK ((status = ANY (ARRAY['accepted'::text, 'expired'::text, 'deleted'::text, 'pending'::text, 'declined'::text])))
);

ALTER TABLE organization_invites ALTER COLUMN id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME organization_invites_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);

CREATE TABLE platform_admins (
    id bigint NOT NULL,
    uuid uuid DEFAULT gen_random_uuid() NOT NULL,
    account_uuid uuid NOT NULL,
    granted_at timestamp with time zone DEFAULT now() NOT NULL,
    granted_by text NOT NULL,
    revoked_at timestamp with time zone,
    revoked_by text
);

ALTER TABLE platform_admins ALTER COLUMN id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME platform_admins_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);

CREATE TABLE platform_oauth_providers (
    id bigint NOT NULL,
    uuid uuid DEFAULT gen_random_uuid() NOT NULL,
    external_id text NOT NULL,
    name text NOT NULL,
    authorize_endpoint text NOT NULL,
    token_endpoint text NOT NULL,
    scope text DEFAULT ''::text NOT NULL,
    client_secret_envelope jsonb,
    token_endpoint_auth_method text DEFAULT 'client_secret_post'::text NOT NULL,
    token_endpoint_encoding text DEFAULT 'form'::text NOT NULL,
    created_by_platform_admin_uuid uuid,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    builtin_key text,
    protected boolean DEFAULT false NOT NULL,
    client_id_envelope jsonb,
    default_secret_name text DEFAULT ''::text NOT NULL,
    default_allowed_hosts jsonb DEFAULT '[]'::jsonb NOT NULL,
    version bigint DEFAULT 1 NOT NULL,
    logo_url text DEFAULT ''::text NOT NULL,
    enabled boolean DEFAULT true NOT NULL,
    archived boolean DEFAULT false NOT NULL,
    workspace_uuid uuid,
    CONSTRAINT platform_oauth_providers_builtin_check CHECK ((((builtin_key IS NULL) AND (NOT protected) AND (external_id <> 'poap_FeishuBuiltinOAuthClient'::text) AND (created_by_platform_admin_uuid IS NOT NULL)) OR ((builtin_key IS NOT NULL) AND (builtin_key = 'feishu'::text) AND protected AND (external_id = 'poap_FeishuBuiltinOAuthClient'::text)))),
    CONSTRAINT platform_oauth_providers_client_id_envelope_check CHECK (((client_id_envelope IS NULL) OR (((jsonb_typeof(client_id_envelope) = 'object'::text) AND (client_id_envelope ?& ARRAY['ciphertext'::text, 'nonce'::text, 'wrapped_dek'::text, 'format_version'::text, 'key_provider'::text, 'key_version'::text]) AND (jsonb_typeof((client_id_envelope -> 'ciphertext'::text)) = 'string'::text) AND (length((client_id_envelope ->> 'ciphertext'::text)) > 0) AND (jsonb_typeof((client_id_envelope -> 'nonce'::text)) = 'string'::text) AND (length((client_id_envelope ->> 'nonce'::text)) > 0) AND (jsonb_typeof((client_id_envelope -> 'wrapped_dek'::text)) = 'string'::text) AND (length((client_id_envelope ->> 'wrapped_dek'::text)) > 0) AND (jsonb_typeof((client_id_envelope -> 'format_version'::text)) = 'number'::text) AND ((client_id_envelope ->> 'format_version'::text) = '1'::text) AND (jsonb_typeof((client_id_envelope -> 'key_provider'::text)) = 'string'::text) AND (length((client_id_envelope ->> 'key_provider'::text)) > 0) AND (jsonb_typeof((client_id_envelope -> 'key_version'::text)) = 'number'::text) AND (((client_id_envelope ->> 'key_version'::text))::bigint > 0)) IS TRUE))),
    CONSTRAINT platform_oauth_providers_client_secret_envelope_check CHECK (((client_secret_envelope IS NULL) OR (((jsonb_typeof(client_secret_envelope) = 'object'::text) AND (client_secret_envelope ?& ARRAY['ciphertext'::text, 'nonce'::text, 'wrapped_dek'::text, 'format_version'::text, 'key_provider'::text, 'key_version'::text]) AND (jsonb_typeof((client_secret_envelope -> 'ciphertext'::text)) = 'string'::text) AND (length((client_secret_envelope ->> 'ciphertext'::text)) > 0) AND (jsonb_typeof((client_secret_envelope -> 'nonce'::text)) = 'string'::text) AND (length((client_secret_envelope ->> 'nonce'::text)) > 0) AND (jsonb_typeof((client_secret_envelope -> 'wrapped_dek'::text)) = 'string'::text) AND (length((client_secret_envelope ->> 'wrapped_dek'::text)) > 0) AND (jsonb_typeof((client_secret_envelope -> 'format_version'::text)) = 'number'::text) AND ((client_secret_envelope ->> 'format_version'::text) = '1'::text) AND (jsonb_typeof((client_secret_envelope -> 'key_provider'::text)) = 'string'::text) AND (length((client_secret_envelope ->> 'key_provider'::text)) > 0) AND (jsonb_typeof((client_secret_envelope -> 'key_version'::text)) = 'number'::text) AND (((client_secret_envelope ->> 'key_version'::text))::bigint > 0)) IS TRUE))),
    CONSTRAINT platform_oauth_providers_clients_check CHECK (((client_id_envelope IS NULL) = (client_secret_envelope IS NULL))),
    CONSTRAINT platform_oauth_providers_default_hosts_check CHECK ((jsonb_typeof(default_allowed_hosts) = 'array'::text)),
    CONSTRAINT platform_oauth_providers_token_endpoint_auth_method_check CHECK ((token_endpoint_auth_method = ANY (ARRAY['client_secret_post'::text, 'client_secret_basic'::text, 'none'::text]))),
    CONSTRAINT platform_oauth_providers_token_endpoint_encoding_check CHECK ((token_endpoint_encoding = ANY (ARRAY['form'::text, 'json'::text]))),
    CONSTRAINT platform_oauth_providers_version_check CHECK ((version > 0)),
    CONSTRAINT platform_oauth_providers_workspace_check CHECK (((workspace_uuid IS NULL) OR (builtin_key IS NULL)))
);

ALTER TABLE platform_oauth_providers ALTER COLUMN id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME platform_oauth_providers_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);

CREATE TABLE sandbox_tool_calls (
    id bigint NOT NULL,
    uuid uuid DEFAULT gen_random_uuid() NOT NULL,
    organization_uuid uuid NOT NULL,
    workspace_uuid uuid NOT NULL,
    code_session_uuid uuid NOT NULL,
    external_id text NOT NULL,
    thread_id text NOT NULL,
    worker_epoch bigint NOT NULL,
    sandbox_uuid uuid,
    attempt integer DEFAULT 0 NOT NULL,
    tool_name text NOT NULL,
    input json,
    state text NOT NULL,
    deadline_at timestamp with time zone NOT NULL,
    lease_expires_at timestamp with time zone,
    cancel_requested_at timestamp with time zone,
    cancel_reason text,
    stop_grace_until timestamp with time zone,
    result jsonb,
    result_object_key text,
    result_bytes bigint,
    result_sha256 text,
    finalizer text,
    finalizer_state jsonb,
    finalize_timeout_ms bigint DEFAULT 30000 NOT NULL,
    finalize_until timestamp with time zone,
    error_code text,
    late_result jsonb,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    finished_at timestamp with time zone,
    timeout_ms bigint,
    oauth_wait_started_at timestamp with time zone,
    CONSTRAINT sandbox_tool_calls_state_check CHECK ((state = ANY (ARRAY['pending'::text, 'dispatched'::text, 'running'::text, 'cancel_requested'::text, 'finalizing'::text, 'succeeded'::text, 'failed'::text, 'cancelled'::text, 'expired'::text, 'lost'::text])))
);

ALTER TABLE sandbox_tool_calls ALTER COLUMN id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME sandbox_tool_calls_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);

CREATE TABLE session_events (
    id bigint NOT NULL,
    uuid uuid DEFAULT gen_random_uuid() NOT NULL,
    external_id text NOT NULL,
    session_external_id text NOT NULL,
    thread_external_id text,
    event_type text NOT NULL,
    payload jsonb NOT NULL,
    processed_at timestamp with time zone,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    deleted_at timestamp with time zone,
    organization_uuid uuid NOT NULL,
    workspace_uuid uuid NOT NULL,
    session_uuid uuid NOT NULL,
    thread_uuid uuid,
    payload_blob_uuid uuid,
    tool_use_id text
);

ALTER TABLE session_events ALTER COLUMN id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME session_events_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);

CREATE TABLE session_identity_bindings (
    id bigint NOT NULL,
    uuid uuid DEFAULT gen_random_uuid() NOT NULL,
    organization_uuid uuid NOT NULL,
    workspace_uuid uuid NOT NULL,
    session_uuid uuid NOT NULL,
    session_external_id text NOT NULL,
    identity_uuid uuid NOT NULL,
    agent_external_id text NOT NULL,
    binding_revision bigint NOT NULL,
    config_revision bigint DEFAULT 0 NOT NULL,
    personal_vault_external_id text DEFAULT ''::text NOT NULL,
    scope_kind text NOT NULL,
    scope_key text NOT NULL,
    channel_external_id text DEFAULT ''::text NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    pairing_external_id text DEFAULT ''::text NOT NULL
);

ALTER TABLE session_identity_bindings ALTER COLUMN id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME session_identity_bindings_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);

CREATE TABLE session_input_requests (
    id bigint NOT NULL,
    uuid uuid DEFAULT gen_random_uuid() NOT NULL,
    external_id text DEFAULT ('sirq_'::text || replace((gen_random_uuid())::text, '-'::text, ''::text)) NOT NULL,
    organization_uuid uuid NOT NULL,
    workspace_uuid uuid NOT NULL,
    session_uuid uuid NOT NULL,
    request_key text NOT NULL,
    fingerprint text NOT NULL,
    event_ids jsonb NOT NULL,
    settled_input_event_ids jsonb NOT NULL,
    handoff_completed boolean DEFAULT false NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL
);

ALTER TABLE session_input_requests ALTER COLUMN id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME session_input_requests_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);

CREATE TABLE session_resources (
    id bigint NOT NULL,
    uuid uuid DEFAULT gen_random_uuid() NOT NULL,
    external_id text NOT NULL,
    session_external_id text NOT NULL,
    resource_type text NOT NULL,
    secret_payload jsonb,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    deleted_at timestamp with time zone,
    organization_uuid uuid NOT NULL,
    workspace_uuid uuid NOT NULL,
    session_uuid uuid NOT NULL,
    path text,
    parent_path text,
    file_uuid uuid,
    expires_at timestamp with time zone,
    source_file_uuid uuid,
    file_ownership text,
    github_repository_url text,
    github_repository_checkout jsonb,
    mount_path text,
    memory_store_uuid uuid,
    retired_memory_store_id text,
    memory_access text,
    memory_description text,
    memory_instructions text,
    memory_name text,
    CONSTRAINT session_resources_explicit_config_check CHECK ((((resource_type = 'file'::text) AND (github_repository_url IS NULL) AND (github_repository_checkout IS NULL) AND (mount_path IS NOT NULL) AND ((file_ownership IS DISTINCT FROM 'owned'::text) OR (mount_path = path)) AND (memory_store_uuid IS NULL) AND (memory_access IS NULL) AND (memory_description IS NULL) AND (memory_instructions IS NULL) AND (memory_name IS NULL)) OR ((resource_type = ANY (ARRAY['directory'::text, 'skill_archive'::text])) AND (github_repository_url IS NULL) AND (github_repository_checkout IS NULL) AND (mount_path IS NULL) AND (memory_store_uuid IS NULL) AND (memory_access IS NULL) AND (memory_description IS NULL) AND (memory_instructions IS NULL) AND (memory_name IS NULL)) OR ((resource_type = 'github_repository'::text) AND (COALESCE(github_repository_url, ''::text) <> ''::text) AND (COALESCE(mount_path, ''::text) <> ''::text) AND (memory_store_uuid IS NULL) AND (memory_access IS NULL) AND (memory_description IS NULL) AND (memory_instructions IS NULL) AND (memory_name IS NULL)) OR ((resource_type = 'memory_store'::text) AND (github_repository_url IS NULL) AND (github_repository_checkout IS NULL) AND ((memory_store_uuid IS NOT NULL) OR ((deleted_at IS NOT NULL) AND (COALESCE(retired_memory_store_id, ''::text) <> ''::text)))))),
    CONSTRAINT session_resources_file_ownership_check CHECK (((file_ownership IS NULL) OR (file_ownership = ANY (ARRAY['referenced'::text, 'owned'::text])))),
    CONSTRAINT session_resources_input_source_check CHECK (((source_file_uuid IS NULL) OR ((resource_type = 'file'::text) AND (file_ownership = 'referenced'::text) AND (file_uuid IS NOT NULL) AND (source_file_uuid <> file_uuid)))),
    CONSTRAINT session_resources_internal_secret_check CHECK (((secret_payload IS NULL) OR (resource_type = 'github_repository'::text))),
    CONSTRAINT session_resources_namespace_shape_check CHECK ((((path IS NULL) AND (parent_path IS NULL) AND (file_uuid IS NULL) AND (file_ownership IS NULL) AND (expires_at IS NULL)) OR ((path IS NOT NULL) AND (parent_path IS NOT NULL) AND (((resource_type = 'file'::text) AND (file_uuid IS NOT NULL) AND (file_ownership IS NOT NULL) AND (file_ownership = ANY (ARRAY['referenced'::text, 'owned'::text])) AND ((file_ownership <> 'referenced'::text) OR (expires_at IS NULL))) OR ((resource_type = 'directory'::text) AND (file_uuid IS NULL) AND (file_ownership IS NULL) AND (expires_at IS NULL)) OR ((resource_type = 'skill_archive'::text) AND (file_ownership IS NULL) AND (expires_at IS NULL) AND ((file_uuid IS NOT NULL) OR (deleted_at IS NOT NULL))))))),
    CONSTRAINT session_resources_parent_path_check CHECK ((((path IS NULL) AND (parent_path IS NULL)) OR ((path IS NOT NULL) AND (parent_path IS NOT NULL) AND (octet_length(parent_path) <= 4096) AND ((parent_path = '/'::text) OR (("left"(parent_path, 1) = '/'::text) AND ("right"(parent_path, 1) <> '/'::text) AND (POSITION(('//'::text) IN (parent_path)) = 0) AND (parent_path !~ '(^|/)\.{1,2}(/|$)'::text)))))),
    CONSTRAINT session_resources_path_check CHECK (((path IS NULL) OR ((path <> '/'::text) AND ("left"(path, 1) = '/'::text) AND ("right"(path, 1) <> '/'::text) AND (POSITION(('//'::text) IN (path)) = 0) AND (octet_length(path) <= 4096) AND (path !~ '(^|/)\.{1,2}(/|$)'::text)))),
    CONSTRAINT session_resources_retired_memory_check CHECK (((retired_memory_store_id IS NULL) OR ((resource_type = 'memory_store'::text) AND (deleted_at IS NOT NULL) AND (memory_store_uuid IS NULL)))),
    CONSTRAINT session_resources_type_check CHECK ((resource_type = ANY (ARRAY['file'::text, 'directory'::text, 'skill_archive'::text, 'github_repository'::text, 'memory_store'::text])))
);

ALTER TABLE session_resources ALTER COLUMN id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME session_resources_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);

CREATE TABLE session_threads (
    id bigint NOT NULL,
    uuid uuid DEFAULT gen_random_uuid() NOT NULL,
    external_id text NOT NULL,
    session_external_id text NOT NULL,
    parent_thread_external_id text,
    agent_snapshot jsonb NOT NULL,
    status text DEFAULT 'idle'::text NOT NULL,
    usage jsonb DEFAULT '{}'::jsonb NOT NULL,
    stats jsonb DEFAULT '{}'::jsonb NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    archived_at timestamp with time zone,
    deleted_at timestamp with time zone,
    organization_uuid uuid NOT NULL,
    workspace_uuid uuid NOT NULL,
    session_uuid uuid NOT NULL,
    parent_thread_uuid uuid,
    stats_initialized boolean DEFAULT false NOT NULL,
    usage_initialized boolean DEFAULT false NOT NULL,
    CONSTRAINT session_threads_status_check CHECK ((status = ANY (ARRAY['rescheduling'::text, 'running'::text, 'idle'::text, 'terminated'::text])))
);

ALTER TABLE session_threads ALTER COLUMN id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME session_threads_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);

CREATE TABLE sessions (
    id bigint NOT NULL,
    uuid uuid DEFAULT gen_random_uuid() NOT NULL,
    external_id text NOT NULL,
    environment_external_id text NOT NULL,
    agent_external_id text NOT NULL,
    agent_version integer NOT NULL,
    agent_snapshot jsonb NOT NULL,
    deployment_external_id text,
    title text,
    metadata jsonb DEFAULT '{}'::jsonb NOT NULL,
    vault_ids jsonb DEFAULT '[]'::jsonb NOT NULL,
    status text DEFAULT 'idle'::text NOT NULL,
    usage jsonb DEFAULT '{}'::jsonb NOT NULL,
    stats jsonb DEFAULT '{}'::jsonb NOT NULL,
    outcome_evaluations jsonb DEFAULT '[]'::jsonb NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    archived_at timestamp with time zone,
    deleted_at timestamp with time zone,
    organization_uuid uuid NOT NULL,
    workspace_uuid uuid NOT NULL,
    created_by_api_key_uuid uuid,
    environment_uuid uuid NOT NULL,
    agent_uuid uuid NOT NULL,
    deployment_uuid uuid,
    budget jsonb,
    budget_reached_at timestamp with time zone,
    budget_removed_at timestamp with time zone,
    identity_uuid uuid,
    CONSTRAINT sessions_agent_version_positive CHECK ((agent_version > 0)),
    CONSTRAINT sessions_status_check CHECK ((status = ANY (ARRAY['rescheduling'::text, 'running'::text, 'idle'::text, 'terminated'::text])))
);

ALTER TABLE sessions ALTER COLUMN id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME sessions_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);

CREATE TABLE skill_versions (
    id bigint NOT NULL,
    uuid uuid DEFAULT gen_random_uuid() NOT NULL,
    external_id text NOT NULL,
    skill_external_id text NOT NULL,
    version text NOT NULL,
    name text NOT NULL,
    description text DEFAULT ''::text NOT NULL,
    directory text NOT NULL,
    s3_bucket text NOT NULL,
    s3_key text NOT NULL,
    size_bytes bigint NOT NULL,
    sha256 text NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    deleted_at timestamp with time zone,
    workspace_uuid uuid NOT NULL,
    skill_uuid uuid NOT NULL,
    created_by_api_key_uuid uuid,
    CONSTRAINT skill_versions_size_bytes_non_negative CHECK ((size_bytes >= 0))
);

ALTER TABLE skill_versions ALTER COLUMN id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME skill_versions_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);

CREATE TABLE skills (
    id bigint NOT NULL,
    uuid uuid DEFAULT gen_random_uuid() NOT NULL,
    external_id text NOT NULL,
    display_title text NOT NULL,
    latest_version text,
    source text DEFAULT 'custom'::text NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    deleted_at timestamp with time zone,
    workspace_uuid uuid NOT NULL,
    created_by_api_key_uuid uuid,
    icon_key text DEFAULT 'blocks'::text NOT NULL,
    CONSTRAINT skills_source_check CHECK ((source = 'custom'::text))
);

ALTER TABLE skills ALTER COLUMN id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME skills_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);

CREATE TABLE telemetry_destination_workspaces (
    id bigint NOT NULL,
    destination_uuid uuid NOT NULL,
    organization_uuid uuid NOT NULL,
    workspace_uuid uuid NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL
);

ALTER TABLE telemetry_destination_workspaces ALTER COLUMN id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME telemetry_destination_workspaces_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);

CREATE TABLE telemetry_destinations (
    id bigint NOT NULL,
    uuid uuid DEFAULT gen_random_uuid() NOT NULL,
    external_id text NOT NULL,
    organization_uuid uuid NOT NULL,
    display_name text,
    endpoint_url text NOT NULL,
    traces_enabled boolean DEFAULT true NOT NULL,
    traces_endpoint_url text NOT NULL,
    traces_content_mode text DEFAULT 'metadata_only'::text NOT NULL,
    traces_max_content_bytes integer NOT NULL,
    workspace_scope text DEFAULT 'all'::text NOT NULL,
    header_names jsonb DEFAULT '[]'::jsonb NOT NULL,
    headers_ciphertext bytea,
    headers_nonce bytea,
    headers_wrapped_dek bytea,
    headers_format_version integer,
    headers_key_provider text,
    headers_key_version bigint,
    state text DEFAULT 'enabled'::text NOT NULL,
    disabled_reason text,
    failure_started_at timestamp with time zone,
    last_error text,
    last_error_at timestamp with time zone,
    last_success_at timestamp with time zone,
    last_test_at timestamp with time zone,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    deleted_at timestamp with time zone,
    CONSTRAINT telemetry_destinations_content_mode_check CHECK ((traces_content_mode = ANY (ARRAY['metadata_only'::text, 'content'::text]))),
    CONSTRAINT telemetry_destinations_state_check CHECK ((state = ANY (ARRAY['enabled'::text, 'disabled'::text]))),
    CONSTRAINT telemetry_destinations_workspace_scope_check CHECK ((workspace_scope = ANY (ARRAY['all'::text, 'include'::text, 'exclude'::text])))
);

ALTER TABLE telemetry_destinations ALTER COLUMN id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME telemetry_destinations_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);

CREATE TABLE transcript_archives (
    id bigint NOT NULL,
    uuid uuid DEFAULT gen_random_uuid() NOT NULL,
    external_id text NOT NULL,
    organization_uuid uuid NOT NULL,
    workspace_uuid uuid NOT NULL,
    code_session_uuid uuid NOT NULL,
    code_session_external_id text NOT NULL,
    from_sequence_num bigint NOT NULL,
    to_sequence_num bigint NOT NULL,
    event_count integer NOT NULL,
    codec text NOT NULL,
    bucket text NOT NULL,
    object_key text NOT NULL,
    size_bytes bigint NOT NULL,
    raw_bytes bigint NOT NULL,
    sha256 text NOT NULL,
    state text DEFAULT 'pending'::text NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT transcript_archives_check CHECK ((to_sequence_num >= from_sequence_num)),
    CONSTRAINT transcript_archives_codec_check CHECK ((codec = 'jsonl+zstd'::text)),
    CONSTRAINT transcript_archives_event_count_check CHECK ((event_count > 0)),
    CONSTRAINT transcript_archives_raw_bytes_check CHECK ((raw_bytes > 0)),
    CONSTRAINT transcript_archives_size_bytes_check CHECK ((size_bytes > 0)),
    CONSTRAINT transcript_archives_state_check CHECK ((state = ANY (ARRAY['pending'::text, 'attached'::text, 'deleting'::text])))
);

ALTER TABLE transcript_archives ALTER COLUMN id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME transcript_archives_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);

CREATE TABLE usage_records (
    id bigint NOT NULL,
    uuid uuid DEFAULT gen_random_uuid() NOT NULL,
    external_id text DEFAULT (gen_random_uuid())::text NOT NULL,
    organization_uuid uuid NOT NULL,
    workspace_uuid uuid NOT NULL,
    attempt_id text NOT NULL,
    source text NOT NULL,
    session_uuid uuid,
    session_external_id text DEFAULT ''::text NOT NULL,
    api_key_uuid uuid,
    user_uuid uuid,
    model text NOT NULL,
    started_at timestamp with time zone NOT NULL,
    ended_at timestamp with time zone NOT NULL,
    input_tokens bigint DEFAULT 0 NOT NULL,
    output_tokens bigint DEFAULT 0 NOT NULL,
    cache_read_tokens bigint DEFAULT 0 NOT NULL,
    cache_write_tokens bigint DEFAULT 0 NOT NULL,
    cache_write_5m_tokens bigint DEFAULT 0 NOT NULL,
    cache_write_1h_tokens bigint DEFAULT 0 NOT NULL,
    search_requests bigint DEFAULT 0 NOT NULL,
    model_cents bigint,
    search_cents bigint DEFAULT 0 NOT NULL,
    complete boolean DEFAULT false NOT NULL,
    price_snapshot jsonb,
    version text DEFAULT 'request_cents_v1'::text NOT NULL,
    finalized boolean DEFAULT true NOT NULL,
    recorded_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT usage_records_cache_read_tokens_check CHECK ((cache_read_tokens >= 0)),
    CONSTRAINT usage_records_cache_write_1h_tokens_check CHECK ((cache_write_1h_tokens >= 0)),
    CONSTRAINT usage_records_cache_write_5m_tokens_check CHECK ((cache_write_5m_tokens >= 0)),
    CONSTRAINT usage_records_cache_write_tokens_check CHECK ((cache_write_tokens >= 0)),
    CONSTRAINT usage_records_input_tokens_check CHECK ((input_tokens >= 0)),
    CONSTRAINT usage_records_model_cents_check CHECK ((model_cents >= 0)),
    CONSTRAINT usage_records_output_tokens_check CHECK ((output_tokens >= 0)),
    CONSTRAINT usage_records_search_cents_check CHECK ((search_cents >= 0)),
    CONSTRAINT usage_records_search_requests_check CHECK ((search_requests >= 0)),
    CONSTRAINT usage_records_source_check CHECK ((source = ANY (ARRAY['managed_agents'::text, 'api'::text, 'workbench'::text])))
);

ALTER TABLE usage_records ALTER COLUMN id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME usage_records_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);

CREATE TABLE vault_credentials (
    id bigint NOT NULL,
    uuid uuid DEFAULT gen_random_uuid() NOT NULL,
    external_id text NOT NULL,
    vault_external_id text NOT NULL,
    display_name text NOT NULL,
    metadata jsonb DEFAULT '{}'::jsonb NOT NULL,
    auth_type text NOT NULL,
    credential_key text NOT NULL,
    auth jsonb NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    archived_at timestamp with time zone,
    deleted_at timestamp with time zone,
    organization_uuid uuid NOT NULL,
    workspace_uuid uuid NOT NULL,
    vault_uuid uuid NOT NULL,
    created_by_api_key_uuid uuid,
    ciphertext bytea,
    nonce bytea,
    wrapped_dek bytea,
    format_version integer,
    key_provider text,
    key_version bigint,
    version bigint DEFAULT 0 NOT NULL,
    CONSTRAINT vault_credentials_auth_type_check CHECK ((auth_type = ANY (ARRAY['mcp_oauth'::text, 'static_bearer'::text, 'environment_variable'::text, 'env_oauth'::text]))),
    CONSTRAINT vault_credentials_display_name_length CHECK ((char_length(display_name) <= 255))
);

ALTER TABLE vault_credentials ALTER COLUMN id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME vault_credentials_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);

CREATE TABLE vaults (
    id bigint NOT NULL,
    uuid uuid DEFAULT gen_random_uuid() NOT NULL,
    external_id text NOT NULL,
    display_name text NOT NULL,
    metadata jsonb DEFAULT '{}'::jsonb NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    archived_at timestamp with time zone,
    deleted_at timestamp with time zone,
    organization_uuid uuid NOT NULL,
    workspace_uuid uuid NOT NULL,
    created_by_api_key_uuid uuid,
    CONSTRAINT vaults_display_name_length CHECK (((char_length(display_name) >= 1) AND (char_length(display_name) <= 255)))
);

ALTER TABLE vaults ALTER COLUMN id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME vaults_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);

CREATE TABLE webhook_endpoints (
    id bigint NOT NULL,
    uuid uuid DEFAULT gen_random_uuid() NOT NULL,
    external_id text NOT NULL,
    url text NOT NULL,
    name text NOT NULL,
    description text DEFAULT ''::text NOT NULL,
    enabled_events jsonb DEFAULT '[]'::jsonb NOT NULL,
    signing_secret text NOT NULL,
    status text DEFAULT 'enabled'::text NOT NULL,
    disabled_reason text,
    consecutive_failures integer DEFAULT 0 NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    deleted_at timestamp with time zone,
    organization_uuid uuid NOT NULL,
    workspace_uuid uuid NOT NULL,
    created_by_api_key_uuid uuid,
    failure_started_at timestamp with time zone,
    CONSTRAINT webhook_endpoints_consecutive_failures_non_negative CHECK ((consecutive_failures >= 0)),
    CONSTRAINT webhook_endpoints_status_check CHECK ((status = ANY (ARRAY['enabled'::text, 'disabled'::text])))
);

ALTER TABLE webhook_endpoints ALTER COLUMN id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME webhook_endpoints_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);

CREATE TABLE workbench_evaluations (
    id bigint NOT NULL,
    revision_uuid text NOT NULL,
    evaluation_uuid text NOT NULL,
    payload jsonb NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    uuid uuid DEFAULT gen_random_uuid() NOT NULL,
    organization_uuid uuid NOT NULL,
    revision_ref_uuid uuid NOT NULL
);

ALTER TABLE workbench_evaluations ALTER COLUMN id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME workbench_evaluations_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);

CREATE TABLE workbench_generated_test_cases (
    id bigint NOT NULL,
    "values" jsonb NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    uuid uuid DEFAULT gen_random_uuid() NOT NULL,
    organization_uuid uuid NOT NULL
);

ALTER TABLE workbench_generated_test_cases ALTER COLUMN id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME workbench_generated_test_cases_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);

CREATE TABLE workbench_prompt_kv (
    id bigint NOT NULL,
    prompt_uuid text NOT NULL,
    key text NOT NULL,
    value text NOT NULL,
    version jsonb,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    uuid uuid DEFAULT gen_random_uuid() NOT NULL,
    organization_uuid uuid NOT NULL,
    prompt_ref_uuid uuid NOT NULL
);

ALTER TABLE workbench_prompt_kv ALTER COLUMN id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME workbench_prompt_kv_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);

CREATE TABLE workbench_prompt_revisions (
    id bigint NOT NULL,
    prompt_uuid text NOT NULL,
    revision_uuid text NOT NULL,
    payload jsonb NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    uuid uuid DEFAULT gen_random_uuid() NOT NULL,
    organization_uuid uuid NOT NULL,
    prompt_ref_uuid uuid NOT NULL
);

ALTER TABLE workbench_prompt_revisions ALTER COLUMN id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME workbench_prompt_revisions_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);

CREATE TABLE workbench_prompts (
    id bigint NOT NULL,
    prompt_uuid text NOT NULL,
    workspace_display_id text DEFAULT 'default'::text NOT NULL,
    name text DEFAULT ''::text NOT NULL,
    is_shared_with_workspace boolean DEFAULT false NOT NULL,
    latest_revision_uuid text,
    deleted_at timestamp with time zone,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    uuid uuid DEFAULT gen_random_uuid() NOT NULL,
    organization_uuid uuid NOT NULL,
    workspace_uuid uuid NOT NULL
);

ALTER TABLE workbench_prompts ALTER COLUMN id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME workbench_prompts_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);

CREATE TABLE workspace_storage_usage (
    files_bytes bigint DEFAULT 0 NOT NULL,
    filestore_bytes bigint DEFAULT 0 NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    workspace_uuid uuid NOT NULL,
    CONSTRAINT workspace_storage_usage_files_bytes_check CHECK ((files_bytes >= 0)),
    CONSTRAINT workspace_storage_usage_filestore_bytes_check CHECK ((filestore_bytes >= 0))
);

ALTER TABLE ONLY agent_versions
    ADD CONSTRAINT agent_versions_agent_version_key UNIQUE (agent_uuid, version);

ALTER TABLE ONLY agent_versions
    ADD CONSTRAINT agent_versions_external_id_key UNIQUE (external_id);

ALTER TABLE ONLY agent_versions
    ADD CONSTRAINT agent_versions_id_pk PRIMARY KEY (id);

ALTER TABLE ONLY agent_versions
    ADD CONSTRAINT agent_versions_uuid_key UNIQUE (uuid);

ALTER TABLE ONLY agent_versions
    ADD CONSTRAINT agent_versions_workspace_agent_version_key UNIQUE (workspace_uuid, agent_external_id, version);

ALTER TABLE ONLY agents
    ADD CONSTRAINT agents_external_id_key UNIQUE (external_id);

ALTER TABLE ONLY agents
    ADD CONSTRAINT agents_id_pk PRIMARY KEY (id);

ALTER TABLE ONLY agents
    ADD CONSTRAINT agents_uuid_key UNIQUE (uuid);

ALTER TABLE ONLY agents
    ADD CONSTRAINT agents_workspace_external_id_key UNIQUE (workspace_uuid, external_id);

ALTER TABLE ONLY brain_image_attachments
    ADD CONSTRAINT brain_image_attachments_external_id_key UNIQUE (external_id);

ALTER TABLE ONLY brain_image_attachments
    ADD CONSTRAINT brain_image_attachments_pkey PRIMARY KEY (id);

ALTER TABLE ONLY brain_image_attachments
    ADD CONSTRAINT brain_image_attachments_uuid_key UNIQUE (uuid);

ALTER TABLE ONLY brain_image_attachments
    ADD CONSTRAINT brain_image_attachments_workspace_uuid_session_uuid_sha256_key UNIQUE (workspace_uuid, session_uuid, sha256);

ALTER TABLE ONLY builtin_skill_versions
    ADD CONSTRAINT builtin_skill_versions_external_id_key UNIQUE (external_id);

ALTER TABLE ONLY builtin_skill_versions
    ADD CONSTRAINT builtin_skill_versions_pkey PRIMARY KEY (id);

ALTER TABLE ONLY builtin_skill_versions
    ADD CONSTRAINT builtin_skill_versions_skill_uuid_version_key UNIQUE (skill_uuid, version);

ALTER TABLE ONLY builtin_skill_versions
    ADD CONSTRAINT builtin_skill_versions_uuid_key UNIQUE (uuid);

ALTER TABLE ONLY builtin_skills
    ADD CONSTRAINT builtin_skills_external_id_key UNIQUE (external_id);

ALTER TABLE ONLY builtin_skills
    ADD CONSTRAINT builtin_skills_id_pk PRIMARY KEY (id);

ALTER TABLE ONLY builtin_skills
    ADD CONSTRAINT builtin_skills_uuid_key UNIQUE (uuid);

ALTER TABLE ONLY channel_agent_settings
    ADD CONSTRAINT channel_agent_settings_id_pk PRIMARY KEY (id);

ALTER TABLE ONLY channel_agent_settings
    ADD CONSTRAINT channel_agent_settings_scope_key UNIQUE (organization_uuid, workspace_uuid, agent_external_id);

ALTER TABLE ONLY channel_agent_settings
    ADD CONSTRAINT channel_agent_settings_uuid_key UNIQUE (uuid);

ALTER TABLE ONLY channel_inputs
    ADD CONSTRAINT channel_inputs_channel_uuid_channel_type_account_id_message_key UNIQUE (channel_uuid, channel_type, account_id, message_id);

ALTER TABLE ONLY channel_inputs
    ADD CONSTRAINT channel_inputs_external_id_key UNIQUE (external_id);

ALTER TABLE ONLY channel_inputs
    ADD CONSTRAINT channel_inputs_pkey PRIMARY KEY (id);

ALTER TABLE ONLY channel_inputs
    ADD CONSTRAINT channel_inputs_uuid_key UNIQUE (uuid);

ALTER TABLE ONLY channel_access_pairings
    ADD CONSTRAINT channel_pairings_external_id_key UNIQUE (external_id);

ALTER TABLE ONLY channel_access_pairings
    ADD CONSTRAINT channel_pairings_id_pk PRIMARY KEY (id);

ALTER TABLE ONLY channel_access_pairings
    ADD CONSTRAINT channel_pairings_target_key UNIQUE (channel_external_id, kind, target);

ALTER TABLE ONLY channel_access_pairings
    ADD CONSTRAINT channel_pairings_uuid_key UNIQUE (uuid);

ALTER TABLE ONLY channel_user_vaults
    ADD CONSTRAINT channel_personal_vaults_organization_uuid_workspace_uuid_ch_key UNIQUE (organization_uuid, workspace_uuid, channel_type, app_id, actor_id);

ALTER TABLE ONLY channel_user_vaults
    ADD CONSTRAINT channel_personal_vaults_pkey PRIMARY KEY (id);

ALTER TABLE ONLY channel_user_vaults
    ADD CONSTRAINT channel_personal_vaults_uuid_key UNIQUE (uuid);

ALTER TABLE ONLY channel_user_vaults
    ADD CONSTRAINT channel_personal_vaults_vault_uuid_key UNIQUE (vault_uuid);

ALTER TABLE ONLY channel_registrations
    ADD CONSTRAINT channel_registrations_external_id_key UNIQUE (external_id);

ALTER TABLE ONLY channel_registrations
    ADD CONSTRAINT channel_registrations_id_pk PRIMARY KEY (id);

ALTER TABLE ONLY channel_registrations
    ADD CONSTRAINT channel_registrations_uuid_key UNIQUE (uuid);

ALTER TABLE ONLY channel_reply_deliveries
    ADD CONSTRAINT channel_reply_deliveries_rebuil_channel_uuid_input_event_id_key UNIQUE (channel_uuid, input_event_id);

ALTER TABLE ONLY channel_reply_deliveries
    ADD CONSTRAINT channel_reply_deliveries_rebuilt_external_id_key UNIQUE (external_id);

ALTER TABLE ONLY channel_reply_deliveries
    ADD CONSTRAINT channel_reply_deliveries_rebuilt_pkey PRIMARY KEY (id);

ALTER TABLE ONLY channel_reply_deliveries
    ADD CONSTRAINT channel_reply_deliveries_rebuilt_uuid_key UNIQUE (uuid);

ALTER TABLE ONLY channel_pairings
    ADD CONSTRAINT channel_scope_pairings_external_id_key UNIQUE (external_id);

ALTER TABLE ONLY channel_pairings
    ADD CONSTRAINT channel_scope_pairings_id_pk PRIMARY KEY (id);

ALTER TABLE ONLY channel_pairings
    ADD CONSTRAINT channel_scope_pairings_uuid_key UNIQUE (uuid);

ALTER TABLE ONLY channel_sessions
    ADD CONSTRAINT channel_sessions_id_pk PRIMARY KEY (id);

ALTER TABLE ONLY channel_sessions
    ADD CONSTRAINT channel_sessions_scope_key UNIQUE (channel_external_id, scope_key);

ALTER TABLE ONLY channel_sessions
    ADD CONSTRAINT channel_sessions_uuid_key UNIQUE (uuid);

ALTER TABLE ONLY channel_workspace_credentials
    ADD CONSTRAINT channel_workspace_credentials_external_id_key UNIQUE (external_id);

ALTER TABLE ONLY channel_workspace_credentials
    ADD CONSTRAINT channel_workspace_credentials_organization_uuid_workspace_u_key UNIQUE (organization_uuid, workspace_uuid);

ALTER TABLE ONLY channel_workspace_credentials
    ADD CONSTRAINT channel_workspace_credentials_pkey PRIMARY KEY (id);

ALTER TABLE ONLY channel_workspace_credentials
    ADD CONSTRAINT channel_workspace_credentials_uuid_key UNIQUE (uuid);

ALTER TABLE ONLY channels
    ADD CONSTRAINT channels_external_id_key UNIQUE (external_id);

ALTER TABLE ONLY channels
    ADD CONSTRAINT channels_id_pk PRIMARY KEY (id);

ALTER TABLE ONLY channels
    ADD CONSTRAINT channels_uuid_key UNIQUE (uuid);

ALTER TABLE ONLY code_session_internal_events
    ADD CONSTRAINT code_session_internal_events_external_id_key UNIQUE (external_id);

ALTER TABLE ONLY code_session_internal_events
    ADD CONSTRAINT code_session_internal_events_id_pk PRIMARY KEY (id);

ALTER TABLE ONLY code_session_internal_events
    ADD CONSTRAINT code_session_internal_events_uuid_key UNIQUE (uuid);

ALTER TABLE ONLY code_session_internal_events
    ADD CONSTRAINT code_session_internal_events_workspace_external_id_key UNIQUE (workspace_uuid, external_id);

ALTER TABLE ONLY code_sessions
    ADD CONSTRAINT code_sessions_external_id_key UNIQUE (external_id);

ALTER TABLE ONLY code_sessions
    ADD CONSTRAINT code_sessions_id_pk PRIMARY KEY (id);

ALTER TABLE ONLY code_sessions
    ADD CONSTRAINT code_sessions_uuid_key UNIQUE (uuid);

ALTER TABLE ONLY code_sessions
    ADD CONSTRAINT code_sessions_workspace_external_id_key UNIQUE (workspace_uuid, external_id);

ALTER TABLE ONLY console_api_keys
    ADD CONSTRAINT console_api_keys_external_id_key UNIQUE (external_id);

ALTER TABLE ONLY console_api_keys
    ADD CONSTRAINT console_api_keys_id_pk PRIMARY KEY (id);

ALTER TABLE ONLY console_api_keys
    ADD CONSTRAINT console_api_keys_key_hash_key UNIQUE (key_hash);

ALTER TABLE ONLY console_api_keys
    ADD CONSTRAINT console_api_keys_uuid_key UNIQUE (uuid);

ALTER TABLE ONLY deployment_runs
    ADD CONSTRAINT deployment_runs_external_id_key UNIQUE (external_id);

ALTER TABLE ONLY deployment_runs
    ADD CONSTRAINT deployment_runs_id_pk PRIMARY KEY (id);

ALTER TABLE ONLY deployment_runs
    ADD CONSTRAINT deployment_runs_uuid_key UNIQUE (uuid);

ALTER TABLE ONLY deployment_runs
    ADD CONSTRAINT deployment_runs_workspace_external_id_key UNIQUE (workspace_uuid, external_id);

ALTER TABLE ONLY deployments
    ADD CONSTRAINT deployments_external_id_key UNIQUE (external_id);

ALTER TABLE ONLY deployments
    ADD CONSTRAINT deployments_id_pk PRIMARY KEY (id);

ALTER TABLE ONLY deployments
    ADD CONSTRAINT deployments_uuid_key UNIQUE (uuid);

ALTER TABLE ONLY deployments
    ADD CONSTRAINT deployments_workspace_external_id_key UNIQUE (workspace_uuid, external_id);

ALTER TABLE ONLY env_oauth_flows
    ADD CONSTRAINT env_oauth_flows_external_id_key UNIQUE (external_id);

ALTER TABLE ONLY env_oauth_flows
    ADD CONSTRAINT env_oauth_flows_pk PRIMARY KEY (id);

ALTER TABLE ONLY env_oauth_flows
    ADD CONSTRAINT env_oauth_flows_uuid_key UNIQUE (uuid);

ALTER TABLE ONLY environment_keys
    ADD CONSTRAINT environment_keys_external_id_key UNIQUE (external_id);

ALTER TABLE ONLY environment_keys
    ADD CONSTRAINT environment_keys_id_pk PRIMARY KEY (id);

ALTER TABLE ONLY environment_keys
    ADD CONSTRAINT environment_keys_key_hash_key UNIQUE (key_hash);

ALTER TABLE ONLY environment_keys
    ADD CONSTRAINT environment_keys_uuid_key UNIQUE (uuid);

ALTER TABLE ONLY environment_sandboxes
    ADD CONSTRAINT environment_sandboxes_external_id_key UNIQUE (external_id);

ALTER TABLE ONLY environment_sandboxes
    ADD CONSTRAINT environment_sandboxes_id_pk PRIMARY KEY (id);

ALTER TABLE ONLY environment_sandboxes
    ADD CONSTRAINT environment_sandboxes_uuid_key UNIQUE (uuid);

ALTER TABLE ONLY environment_work
    ADD CONSTRAINT environment_work_external_id_key UNIQUE (external_id);

ALTER TABLE ONLY environment_work
    ADD CONSTRAINT environment_work_id_pk PRIMARY KEY (id);

ALTER TABLE ONLY environment_work
    ADD CONSTRAINT environment_work_uuid_key UNIQUE (uuid);

ALTER TABLE ONLY environment_work
    ADD CONSTRAINT environment_work_workspace_external_id_key UNIQUE (workspace_uuid, external_id);

ALTER TABLE ONLY environment_worker_polls
    ADD CONSTRAINT environment_worker_polls_environment_worker_key UNIQUE (environment_uuid, worker_id);

ALTER TABLE ONLY environment_worker_polls
    ADD CONSTRAINT environment_worker_polls_id_pk PRIMARY KEY (id);

ALTER TABLE ONLY environment_worker_polls
    ADD CONSTRAINT environment_worker_polls_uuid_key UNIQUE (uuid);

ALTER TABLE ONLY environments
    ADD CONSTRAINT environments_external_id_key UNIQUE (external_id);

ALTER TABLE ONLY environments
    ADD CONSTRAINT environments_id_pk PRIMARY KEY (id);

ALTER TABLE ONLY environments
    ADD CONSTRAINT environments_uuid_key UNIQUE (uuid);

ALTER TABLE ONLY environments
    ADD CONSTRAINT environments_workspace_external_id_key UNIQUE (workspace_uuid, external_id);

ALTER TABLE ONLY evaluation_cases
    ADD CONSTRAINT evaluation_cases_external_id_key UNIQUE (external_id);

ALTER TABLE ONLY evaluation_cases
    ADD CONSTRAINT evaluation_cases_pkey PRIMARY KEY (id);

ALTER TABLE ONLY evaluation_cases
    ADD CONSTRAINT evaluation_cases_uuid_key UNIQUE (uuid);

ALTER TABLE ONLY evaluation_dataset_versions
    ADD CONSTRAINT evaluation_dataset_versions_dataset_uuid_version_key UNIQUE (dataset_uuid, version);

ALTER TABLE ONLY evaluation_dataset_versions
    ADD CONSTRAINT evaluation_dataset_versions_external_id_key UNIQUE (external_id);

ALTER TABLE ONLY evaluation_dataset_versions
    ADD CONSTRAINT evaluation_dataset_versions_pkey PRIMARY KEY (id);

ALTER TABLE ONLY evaluation_dataset_versions
    ADD CONSTRAINT evaluation_dataset_versions_uuid_key UNIQUE (uuid);

ALTER TABLE ONLY evaluation_datasets
    ADD CONSTRAINT evaluation_datasets_external_id_key UNIQUE (external_id);

ALTER TABLE ONLY evaluation_datasets
    ADD CONSTRAINT evaluation_datasets_pkey PRIMARY KEY (id);

ALTER TABLE ONLY evaluation_datasets
    ADD CONSTRAINT evaluation_datasets_uuid_key UNIQUE (uuid);

ALTER TABLE ONLY evaluation_rubric_versions
    ADD CONSTRAINT evaluation_rubric_versions_external_id_key UNIQUE (external_id);

ALTER TABLE ONLY evaluation_rubric_versions
    ADD CONSTRAINT evaluation_rubric_versions_pkey PRIMARY KEY (id);

ALTER TABLE ONLY evaluation_rubric_versions
    ADD CONSTRAINT evaluation_rubric_versions_rubric_uuid_version_key UNIQUE (rubric_uuid, version);

ALTER TABLE ONLY evaluation_rubric_versions
    ADD CONSTRAINT evaluation_rubric_versions_uuid_key UNIQUE (uuid);

ALTER TABLE ONLY evaluation_rubrics
    ADD CONSTRAINT evaluation_rubrics_external_id_key UNIQUE (external_id);

ALTER TABLE ONLY evaluation_rubrics
    ADD CONSTRAINT evaluation_rubrics_pkey PRIMARY KEY (id);

ALTER TABLE ONLY evaluation_rubrics
    ADD CONSTRAINT evaluation_rubrics_uuid_key UNIQUE (uuid);

ALTER TABLE ONLY evaluation_task_items
    ADD CONSTRAINT evaluation_task_items_external_id_key UNIQUE (external_id);

ALTER TABLE ONLY evaluation_task_items
    ADD CONSTRAINT evaluation_task_items_pkey PRIMARY KEY (id);

ALTER TABLE ONLY evaluation_task_items
    ADD CONSTRAINT evaluation_task_items_uuid_key UNIQUE (uuid);

ALTER TABLE ONLY evaluation_task_scores
    ADD CONSTRAINT evaluation_task_scores_external_id_key UNIQUE (external_id);

ALTER TABLE ONLY evaluation_task_scores
    ADD CONSTRAINT evaluation_task_scores_item_uuid_key UNIQUE (item_uuid);

ALTER TABLE ONLY evaluation_task_scores
    ADD CONSTRAINT evaluation_task_scores_pkey PRIMARY KEY (id);

ALTER TABLE ONLY evaluation_task_scores
    ADD CONSTRAINT evaluation_task_scores_uuid_key UNIQUE (uuid);

ALTER TABLE ONLY evaluation_tasks
    ADD CONSTRAINT evaluation_tasks_external_id_key UNIQUE (external_id);

ALTER TABLE ONLY evaluation_tasks
    ADD CONSTRAINT evaluation_tasks_pkey PRIMARY KEY (id);

ALTER TABLE ONLY evaluation_tasks
    ADD CONSTRAINT evaluation_tasks_uuid_key UNIQUE (uuid);

ALTER TABLE ONLY event_payload_blobs
    ADD CONSTRAINT event_payload_blobs_external_id_key UNIQUE (external_id);

ALTER TABLE ONLY event_payload_blobs
    ADD CONSTRAINT event_payload_blobs_pkey PRIMARY KEY (id);

ALTER TABLE ONLY event_payload_blobs
    ADD CONSTRAINT event_payload_blobs_uuid_key UNIQUE (uuid);

ALTER TABLE ONLY external_keys
    ADD CONSTRAINT external_keys_external_id_key UNIQUE (external_id);

ALTER TABLE ONLY external_keys
    ADD CONSTRAINT external_keys_id_pk PRIMARY KEY (id);

ALTER TABLE ONLY external_keys
    ADD CONSTRAINT external_keys_uuid_key UNIQUE (uuid);

ALTER TABLE ONLY files
    ADD CONSTRAINT files_external_id_key UNIQUE (external_id);

ALTER TABLE ONLY files
    ADD CONSTRAINT files_id_pk PRIMARY KEY (id);

ALTER TABLE ONLY files
    ADD CONSTRAINT files_uuid_key UNIQUE (uuid);

ALTER TABLE ONLY filestore_filesystems
    ADD CONSTRAINT filestore_filesystems_id_pk PRIMARY KEY (id);

ALTER TABLE ONLY filestore_filesystems
    ADD CONSTRAINT filestore_filesystems_uuid_key UNIQUE (uuid);

ALTER TABLE ONLY filestore_filesystems
    ADD CONSTRAINT filestore_filesystems_workspace_uuid_external_id_key UNIQUE (workspace_uuid, external_id);

ALTER TABLE ONLY identities
    ADD CONSTRAINT identities_external_id_key UNIQUE (external_id);

ALTER TABLE ONLY identities
    ADD CONSTRAINT identities_id_pk PRIMARY KEY (id);

ALTER TABLE ONLY identities
    ADD CONSTRAINT identities_uuid_key UNIQUE (uuid);

ALTER TABLE ONLY identity_actor_links
    ADD CONSTRAINT identity_actor_links_actor_key UNIQUE (organization_uuid, workspace_uuid, channel_type, app_id, actor_id);

ALTER TABLE ONLY identity_actor_links
    ADD CONSTRAINT identity_actor_links_id_pk PRIMARY KEY (id);

ALTER TABLE ONLY identity_actor_links
    ADD CONSTRAINT identity_actor_links_uuid_key UNIQUE (uuid);

ALTER TABLE ONLY identity_cleanup_runs
    ADD CONSTRAINT identity_cleanup_runs_external_id_key UNIQUE (external_id);

ALTER TABLE ONLY identity_cleanup_runs
    ADD CONSTRAINT identity_cleanup_runs_id_pk PRIMARY KEY (id);

ALTER TABLE ONLY identity_cleanup_runs
    ADD CONSTRAINT identity_cleanup_runs_uuid_key UNIQUE (uuid);

ALTER TABLE ONLY identity_configs
    ADD CONSTRAINT identity_configs_external_id_key UNIQUE (external_id);

ALTER TABLE ONLY identity_configs
    ADD CONSTRAINT identity_configs_id_pk PRIMARY KEY (id);

ALTER TABLE ONLY identity_configs
    ADD CONSTRAINT identity_configs_uuid_key UNIQUE (uuid);

ALTER TABLE ONLY jobs
    ADD CONSTRAINT jobs_external_id_key UNIQUE (external_id);

ALTER TABLE ONLY jobs
    ADD CONSTRAINT jobs_id_pk PRIMARY KEY (id);

ALTER TABLE ONLY jobs
    ADD CONSTRAINT jobs_uuid_key UNIQUE (uuid);

ALTER TABLE ONLY llm_model_prices
    ADD CONSTRAINT llm_model_prices_organization_uuid_workspace_uuid_provider__key UNIQUE (organization_uuid, workspace_uuid, provider_uuid, model);

ALTER TABLE ONLY llm_model_prices
    ADD CONSTRAINT llm_model_prices_pkey PRIMARY KEY (id);

ALTER TABLE ONLY llm_model_prices
    ADD CONSTRAINT llm_model_prices_uuid_key UNIQUE (uuid);

ALTER TABLE ONLY llm_providers
    ADD CONSTRAINT llm_providers_external_id_key UNIQUE (external_id);

ALTER TABLE ONLY llm_providers
    ADD CONSTRAINT llm_providers_id_pk PRIMARY KEY (id);

ALTER TABLE ONLY llm_providers
    ADD CONSTRAINT llm_providers_organization_slug_key UNIQUE (organization_uuid, slug);

ALTER TABLE ONLY llm_providers
    ADD CONSTRAINT llm_providers_uuid_key UNIQUE (uuid);

ALTER TABLE ONLY mcp_oauth_flows
    ADD CONSTRAINT mcp_oauth_flows_external_id_key UNIQUE (external_id);

ALTER TABLE ONLY mcp_oauth_flows
    ADD CONSTRAINT mcp_oauth_flows_id_pk PRIMARY KEY (id);

ALTER TABLE ONLY mcp_oauth_flows
    ADD CONSTRAINT mcp_oauth_flows_uuid_key UNIQUE (uuid);

ALTER TABLE ONLY mcp_servers
    ADD CONSTRAINT mcp_servers_external_id_unique UNIQUE (external_id);

ALTER TABLE ONLY mcp_servers
    ADD CONSTRAINT mcp_servers_pkey PRIMARY KEY (id);

ALTER TABLE ONLY mcp_servers
    ADD CONSTRAINT mcp_servers_uuid_unique UNIQUE (uuid);

ALTER TABLE ONLY mcp_tool_catalogs
    ADD CONSTRAINT mcp_tool_catalogs_external_id_key UNIQUE (external_id);

ALTER TABLE ONLY mcp_tool_catalogs
    ADD CONSTRAINT mcp_tool_catalogs_id_pk PRIMARY KEY (id);

ALTER TABLE ONLY mcp_tool_catalogs
    ADD CONSTRAINT mcp_tool_catalogs_transport_endpoint_url_key UNIQUE (transport_type, endpoint_url);

ALTER TABLE ONLY mcp_tool_catalogs
    ADD CONSTRAINT mcp_tool_catalogs_uuid_key UNIQUE (uuid);

ALTER TABLE ONLY mcp_tunnel_certificates
    ADD CONSTRAINT mcp_tunnel_certificates_external_id_key UNIQUE (external_id);

ALTER TABLE ONLY mcp_tunnel_certificates
    ADD CONSTRAINT mcp_tunnel_certificates_id_pk PRIMARY KEY (id);

ALTER TABLE ONLY mcp_tunnel_certificates
    ADD CONSTRAINT mcp_tunnel_certificates_uuid_key UNIQUE (uuid);

ALTER TABLE ONLY mcp_tunnel_token_versions
    ADD CONSTRAINT mcp_tunnel_token_versions_external_id_key UNIQUE (external_id);

ALTER TABLE ONLY mcp_tunnel_token_versions
    ADD CONSTRAINT mcp_tunnel_token_versions_id_pk PRIMARY KEY (id);

ALTER TABLE ONLY mcp_tunnel_token_versions
    ADD CONSTRAINT mcp_tunnel_token_versions_token_hash_key UNIQUE (token_hash);

ALTER TABLE ONLY mcp_tunnel_token_versions
    ADD CONSTRAINT mcp_tunnel_token_versions_tunnel_version_key UNIQUE (tunnel_uuid, version);

ALTER TABLE ONLY mcp_tunnel_token_versions
    ADD CONSTRAINT mcp_tunnel_token_versions_uuid_key UNIQUE (uuid);

ALTER TABLE ONLY mcp_tunnels
    ADD CONSTRAINT mcp_tunnels_domain_key UNIQUE (domain);

ALTER TABLE ONLY mcp_tunnels
    ADD CONSTRAINT mcp_tunnels_external_id_key UNIQUE (external_id);

ALTER TABLE ONLY mcp_tunnels
    ADD CONSTRAINT mcp_tunnels_id_pk PRIMARY KEY (id);

ALTER TABLE ONLY mcp_tunnels
    ADD CONSTRAINT mcp_tunnels_uuid_key UNIQUE (uuid);

ALTER TABLE ONLY memories
    ADD CONSTRAINT memories_external_id_key UNIQUE (external_id);

ALTER TABLE ONLY memories
    ADD CONSTRAINT memories_id_pk PRIMARY KEY (id);

ALTER TABLE ONLY memories
    ADD CONSTRAINT memories_uuid_key UNIQUE (uuid);

ALTER TABLE ONLY memories
    ADD CONSTRAINT memories_workspace_external_id_key UNIQUE (workspace_uuid, external_id);

ALTER TABLE ONLY memory_stores
    ADD CONSTRAINT memory_stores_external_id_key UNIQUE (external_id);

ALTER TABLE ONLY memory_stores
    ADD CONSTRAINT memory_stores_id_pk PRIMARY KEY (id);

ALTER TABLE ONLY memory_stores
    ADD CONSTRAINT memory_stores_uuid_key UNIQUE (uuid);

ALTER TABLE ONLY memory_stores
    ADD CONSTRAINT memory_stores_workspace_external_id_key UNIQUE (workspace_uuid, external_id);

ALTER TABLE ONLY memory_versions
    ADD CONSTRAINT memory_versions_external_id_key UNIQUE (external_id);

ALTER TABLE ONLY memory_versions
    ADD CONSTRAINT memory_versions_id_pk PRIMARY KEY (id);

ALTER TABLE ONLY memory_versions
    ADD CONSTRAINT memory_versions_uuid_key UNIQUE (uuid);

ALTER TABLE ONLY memory_versions
    ADD CONSTRAINT memory_versions_workspace_external_id_key UNIQUE (workspace_uuid, external_id);

ALTER TABLE ONLY message_batch_requests
    ADD CONSTRAINT message_batch_requests_custom_id_key UNIQUE (message_batch_uuid, custom_id);

ALTER TABLE ONLY message_batch_requests
    ADD CONSTRAINT message_batch_requests_external_id_key UNIQUE (external_id);

ALTER TABLE ONLY message_batch_requests
    ADD CONSTRAINT message_batch_requests_id_pk PRIMARY KEY (id);

ALTER TABLE ONLY message_batch_requests
    ADD CONSTRAINT message_batch_requests_index_key UNIQUE (message_batch_uuid, request_index);

ALTER TABLE ONLY message_batch_requests
    ADD CONSTRAINT message_batch_requests_uuid_key UNIQUE (uuid);

ALTER TABLE ONLY message_batches
    ADD CONSTRAINT message_batches_external_id_key UNIQUE (external_id);

ALTER TABLE ONLY message_batches
    ADD CONSTRAINT message_batches_id_pk PRIMARY KEY (id);

ALTER TABLE ONLY message_batches
    ADD CONSTRAINT message_batches_uuid_key UNIQUE (uuid);

ALTER TABLE ONLY model_price_catalog
    ADD CONSTRAINT model_price_catalog_pkey PRIMARY KEY (id);

ALTER TABLE ONLY model_price_catalog
    ADD CONSTRAINT model_price_catalog_source_model_key UNIQUE (source, model);

ALTER TABLE ONLY model_price_catalog
    ADD CONSTRAINT model_price_catalog_uuid_key UNIQUE (uuid);

ALTER TABLE ONLY organization_invites
    ADD CONSTRAINT organization_invites_external_id_key UNIQUE (external_id);

ALTER TABLE ONLY organization_invites
    ADD CONSTRAINT organization_invites_id_pk PRIMARY KEY (id);

ALTER TABLE ONLY organization_invites
    ADD CONSTRAINT organization_invites_uuid_key UNIQUE (uuid);

ALTER TABLE ONLY platform_admins
    ADD CONSTRAINT platform_admins_account_uuid_key UNIQUE (account_uuid);

ALTER TABLE ONLY platform_admins
    ADD CONSTRAINT platform_admins_pkey PRIMARY KEY (id);

ALTER TABLE ONLY platform_admins
    ADD CONSTRAINT platform_admins_uuid_key UNIQUE (uuid);

ALTER TABLE ONLY platform_oauth_providers
    ADD CONSTRAINT platform_oauth_providers_builtin_key UNIQUE (builtin_key);

ALTER TABLE ONLY platform_oauth_providers
    ADD CONSTRAINT platform_oauth_providers_external_id_key UNIQUE (external_id);

ALTER TABLE ONLY platform_oauth_providers
    ADD CONSTRAINT platform_oauth_providers_pk PRIMARY KEY (id);

ALTER TABLE ONLY platform_oauth_providers
    ADD CONSTRAINT platform_oauth_providers_uuid_key UNIQUE (uuid);

ALTER TABLE ONLY sandbox_tool_calls
    ADD CONSTRAINT sandbox_tool_calls_code_session_uuid_thread_id_external_id_key UNIQUE (code_session_uuid, thread_id, external_id);

ALTER TABLE ONLY sandbox_tool_calls
    ADD CONSTRAINT sandbox_tool_calls_pkey PRIMARY KEY (id);

ALTER TABLE ONLY sandbox_tool_calls
    ADD CONSTRAINT sandbox_tool_calls_uuid_key UNIQUE (uuid);

ALTER TABLE ONLY session_events
    ADD CONSTRAINT session_events_external_id_key UNIQUE (external_id);

ALTER TABLE ONLY session_events
    ADD CONSTRAINT session_events_id_pk PRIMARY KEY (id);

ALTER TABLE ONLY session_events
    ADD CONSTRAINT session_events_uuid_key UNIQUE (uuid);

ALTER TABLE ONLY session_events
    ADD CONSTRAINT session_events_workspace_external_id_key UNIQUE (workspace_uuid, external_id);

ALTER TABLE ONLY session_identity_bindings
    ADD CONSTRAINT session_identity_bindings_id_pk PRIMARY KEY (id);

ALTER TABLE ONLY session_identity_bindings
    ADD CONSTRAINT session_identity_bindings_session_key UNIQUE (session_uuid);

ALTER TABLE ONLY session_identity_bindings
    ADD CONSTRAINT session_identity_bindings_uuid_key UNIQUE (uuid);

ALTER TABLE ONLY session_input_requests
    ADD CONSTRAINT session_input_requests_external_id_key UNIQUE (external_id);

ALTER TABLE ONLY session_input_requests
    ADD CONSTRAINT session_input_requests_organization_uuid_workspace_uuid_ses_key UNIQUE (organization_uuid, workspace_uuid, session_uuid, request_key);

ALTER TABLE ONLY session_input_requests
    ADD CONSTRAINT session_input_requests_pkey PRIMARY KEY (id);

ALTER TABLE ONLY session_input_requests
    ADD CONSTRAINT session_input_requests_uuid_key UNIQUE (uuid);

ALTER TABLE ONLY session_resources
    ADD CONSTRAINT session_resources_external_id_key UNIQUE (external_id);

ALTER TABLE ONLY session_resources
    ADD CONSTRAINT session_resources_id_pk PRIMARY KEY (id);

ALTER TABLE ONLY session_resources
    ADD CONSTRAINT session_resources_uuid_key UNIQUE (uuid);

ALTER TABLE ONLY session_resources
    ADD CONSTRAINT session_resources_workspace_external_id_key UNIQUE (workspace_uuid, external_id);

ALTER TABLE ONLY session_threads
    ADD CONSTRAINT session_threads_external_id_key UNIQUE (external_id);

ALTER TABLE ONLY session_threads
    ADD CONSTRAINT session_threads_id_pk PRIMARY KEY (id);

ALTER TABLE ONLY session_threads
    ADD CONSTRAINT session_threads_uuid_key UNIQUE (uuid);

ALTER TABLE ONLY session_threads
    ADD CONSTRAINT session_threads_workspace_external_id_key UNIQUE (workspace_uuid, external_id);

ALTER TABLE ONLY sessions
    ADD CONSTRAINT sessions_external_id_key UNIQUE (external_id);

ALTER TABLE ONLY sessions
    ADD CONSTRAINT sessions_id_pk PRIMARY KEY (id);

ALTER TABLE ONLY sessions
    ADD CONSTRAINT sessions_uuid_key UNIQUE (uuid);

ALTER TABLE ONLY sessions
    ADD CONSTRAINT sessions_workspace_external_id_key UNIQUE (workspace_uuid, external_id);

ALTER TABLE ONLY skill_versions
    ADD CONSTRAINT skill_versions_external_id_key UNIQUE (external_id);

ALTER TABLE ONLY skill_versions
    ADD CONSTRAINT skill_versions_id_pk PRIMARY KEY (id);

ALTER TABLE ONLY skill_versions
    ADD CONSTRAINT skill_versions_skill_version_key UNIQUE (skill_uuid, version);

ALTER TABLE ONLY skill_versions
    ADD CONSTRAINT skill_versions_uuid_key UNIQUE (uuid);

ALTER TABLE ONLY skills
    ADD CONSTRAINT skills_external_id_key UNIQUE (external_id);

ALTER TABLE ONLY skills
    ADD CONSTRAINT skills_id_pk PRIMARY KEY (id);

ALTER TABLE ONLY skills
    ADD CONSTRAINT skills_uuid_key UNIQUE (uuid);

ALTER TABLE ONLY skills
    ADD CONSTRAINT skills_workspace_external_id_key UNIQUE (workspace_uuid, external_id);

ALTER TABLE ONLY telemetry_destination_workspaces
    ADD CONSTRAINT telemetry_destination_workspaces_pkey PRIMARY KEY (id);

ALTER TABLE ONLY telemetry_destinations
    ADD CONSTRAINT telemetry_destinations_pkey PRIMARY KEY (id);

ALTER TABLE ONLY telemetry_destinations
    ADD CONSTRAINT telemetry_destinations_uuid_key UNIQUE (uuid);

ALTER TABLE ONLY transcript_archives
    ADD CONSTRAINT transcript_archives_external_id_key UNIQUE (external_id);

ALTER TABLE ONLY transcript_archives
    ADD CONSTRAINT transcript_archives_pkey PRIMARY KEY (id);

ALTER TABLE ONLY transcript_archives
    ADD CONSTRAINT transcript_archives_uuid_key UNIQUE (uuid);

ALTER TABLE ONLY usage_records
    ADD CONSTRAINT usage_records_pkey PRIMARY KEY (id);

ALTER TABLE ONLY usage_records
    ADD CONSTRAINT usage_records_uuid_key UNIQUE (uuid);

ALTER TABLE ONLY usage_records
    ADD CONSTRAINT usage_records_workspace_uuid_source_attempt_id_key UNIQUE (workspace_uuid, source, attempt_id);

ALTER TABLE ONLY vault_credentials
    ADD CONSTRAINT vault_credentials_external_id_key UNIQUE (external_id);

ALTER TABLE ONLY vault_credentials
    ADD CONSTRAINT vault_credentials_id_pk PRIMARY KEY (id);

ALTER TABLE ONLY vault_credentials
    ADD CONSTRAINT vault_credentials_uuid_key UNIQUE (uuid);

ALTER TABLE ONLY vault_credentials
    ADD CONSTRAINT vault_credentials_workspace_external_id_key UNIQUE (workspace_uuid, external_id);

ALTER TABLE ONLY vaults
    ADD CONSTRAINT vaults_external_id_key UNIQUE (external_id);

ALTER TABLE ONLY vaults
    ADD CONSTRAINT vaults_id_pk PRIMARY KEY (id);

ALTER TABLE ONLY vaults
    ADD CONSTRAINT vaults_uuid_key UNIQUE (uuid);

ALTER TABLE ONLY vaults
    ADD CONSTRAINT vaults_workspace_external_id_key UNIQUE (workspace_uuid, external_id);

ALTER TABLE ONLY webhook_endpoints
    ADD CONSTRAINT webhook_endpoints_external_id_key UNIQUE (external_id);

ALTER TABLE ONLY webhook_endpoints
    ADD CONSTRAINT webhook_endpoints_id_pk PRIMARY KEY (id);

ALTER TABLE ONLY webhook_endpoints
    ADD CONSTRAINT webhook_endpoints_uuid_key UNIQUE (uuid);

ALTER TABLE ONLY webhook_endpoints
    ADD CONSTRAINT webhook_endpoints_workspace_external_id_key UNIQUE (workspace_uuid, external_id);

ALTER TABLE ONLY workbench_evaluations
    ADD CONSTRAINT workbench_evaluations_id_pk PRIMARY KEY (id);

ALTER TABLE ONLY workbench_generated_test_cases
    ADD CONSTRAINT workbench_generated_test_cases_id_pk PRIMARY KEY (id);

ALTER TABLE ONLY workbench_prompt_kv
    ADD CONSTRAINT workbench_prompt_kv_id_pk PRIMARY KEY (id);

ALTER TABLE ONLY workbench_prompt_revisions
    ADD CONSTRAINT workbench_prompt_revisions_id_pk PRIMARY KEY (id);

ALTER TABLE ONLY workbench_prompts
    ADD CONSTRAINT workbench_prompts_id_pk PRIMARY KEY (id);

ALTER TABLE ONLY workspace_storage_usage
    ADD CONSTRAINT workspace_storage_usage_pk PRIMARY KEY (workspace_uuid);

CREATE INDEX agent_versions_workspace_agent_version_v2_idx ON agent_versions USING btree (workspace_uuid, agent_uuid, version DESC, uuid DESC);

CREATE INDEX agents_workspace_active_created_v2_idx ON agents USING btree (workspace_uuid, created_at DESC, uuid DESC) WHERE ((deleted_at IS NULL) AND (archived_at IS NULL));

CREATE INDEX agents_workspace_created_v2_idx ON agents USING btree (workspace_uuid, created_at DESC, uuid DESC) WHERE (deleted_at IS NULL);

CREATE INDEX brain_image_attachments_cleanup ON brain_image_attachments USING btree (state, created_at);

CREATE INDEX brain_image_attachments_session_cleanup ON brain_image_attachments USING btree (session_uuid, workspace_uuid, created_at) WHERE (state = ANY (ARRAY['pending'::text, 'attached'::text]));

CREATE INDEX builtin_skill_versions_skill_created_v1_idx ON builtin_skill_versions USING btree (skill_uuid, created_at DESC, id DESC) WHERE (deleted_at IS NULL);

CREATE INDEX builtin_skill_versions_skill_version_v1_idx ON builtin_skill_versions USING btree (skill_external_id, version) WHERE (deleted_at IS NULL);

CREATE INDEX builtin_skills_created_v1_idx ON builtin_skills USING btree (created_at DESC, id DESC) WHERE (deleted_at IS NULL);

CREATE INDEX channel_inputs_recovery_idx ON channel_inputs USING btree (channel_uuid, channel_type, account_id, lease_until) WHERE (state = ANY (ARRAY['received'::text, 'buffering'::text, 'prepared'::text, 'accepted'::text]));

CREATE INDEX channel_pairings_channel_v1_idx ON channel_access_pairings USING btree (channel_external_id, created_at);

CREATE INDEX channel_registrations_heartbeat_v1_idx ON channel_registrations USING btree (phase, heartbeat_at);

CREATE UNIQUE INDEX channel_registrations_qr_channel_v1_idx ON channel_registrations USING btree (channel_external_id) WHERE (kind = 'qr'::text);

CREATE INDEX channel_registrations_workspace_v1_idx ON channel_registrations USING btree (organization_uuid, workspace_uuid, created_at DESC);

CREATE INDEX channel_reply_deliveries_resume_idx ON channel_reply_deliveries USING btree (channel_uuid, lease_until) WHERE (state = ANY (ARRAY['sent'::text, 'sending'::text]));

CREATE UNIQUE INDEX channel_scope_pairings_open_v1_idx ON channel_pairings USING btree (channel_uuid, scope_kind, platform_account, remote_id) WHERE (status = ANY (ARRAY['pending'::text, 'active'::text]));

CREATE INDEX channel_scope_pairings_workspace_v1_idx ON channel_pairings USING btree (workspace_uuid, external_id DESC);

CREATE INDEX channels_agent_v1_idx ON channels USING btree (organization_uuid, workspace_uuid, agent_external_id, created_at DESC) WHERE (deleted_at IS NULL);

CREATE UNIQUE INDEX channels_bound_app_v1_idx ON channels USING btree (app_id) WHERE ((deleted_at IS NULL) AND (binding_status = 'bound'::text));

CREATE INDEX channels_fixed_identity_v1_idx ON channels USING btree (workspace_uuid, identity_uuid) WHERE ((deleted_at IS NULL) AND (identity_resolution_mode = 'fixed'::text) AND (entry_closed = false));

CREATE INDEX code_session_internal_events_deleted_session_idx ON code_session_internal_events USING btree (code_session_uuid, deleted_at) INCLUDE (organization_uuid, workspace_uuid, code_session_external_id, sequence_num) WHERE (deleted_at IS NOT NULL);

CREATE INDEX code_session_internal_events_foreground_compaction_v2_idx ON code_session_internal_events USING btree (workspace_uuid, code_session_uuid, sequence_num DESC) WHERE ((deleted_at IS NULL) AND (agent_id IS NULL) AND is_compaction);

CREATE INDEX code_session_internal_events_foreground_list_v2_idx ON code_session_internal_events USING btree (workspace_uuid, code_session_uuid, sequence_num) WHERE ((deleted_at IS NULL) AND (agent_id IS NULL));

CREATE UNIQUE INDEX code_session_internal_events_idempotency_v2_key ON code_session_internal_events USING btree (workspace_uuid, idempotency_key) WHERE ((deleted_at IS NULL) AND (idempotency_key <> ''::text));

CREATE INDEX code_session_internal_events_payload_blob_idx ON code_session_internal_events USING btree (payload_blob_uuid) WHERE ((payload_blob_uuid IS NOT NULL) AND (deleted_at IS NULL));

CREATE UNIQUE INDEX code_session_internal_events_sequence_v2_key ON code_session_internal_events USING btree (workspace_uuid, code_session_uuid, sequence_num) WHERE (deleted_at IS NULL);

CREATE INDEX code_session_internal_events_subagent_compaction_v2_idx ON code_session_internal_events USING btree (workspace_uuid, code_session_uuid, agent_id, sequence_num DESC) WHERE ((deleted_at IS NULL) AND (agent_id IS NOT NULL) AND is_compaction);

CREATE INDEX code_session_internal_events_subagent_list_v2_idx ON code_session_internal_events USING btree (workspace_uuid, code_session_uuid, agent_id, sequence_num) WHERE ((deleted_at IS NULL) AND (agent_id IS NOT NULL));

CREATE INDEX code_sessions_active_worker_state_v1_idx ON code_sessions USING btree (worker_status, connection_status) WHERE ((status = 'active'::text) AND (deleted_at IS NULL));

CREATE INDEX code_sessions_idle_reclaim_idx ON code_sessions USING btree (idle_since, uuid) WHERE ((status = 'active'::text) AND (worker_status = 'idle'::text) AND (deleted_at IS NULL));

CREATE UNIQUE INDEX code_sessions_oauth_access_token_hash_key ON code_sessions USING btree (oauth_access_token_hash) WHERE ((oauth_access_token_hash IS NOT NULL) AND (deleted_at IS NULL));

CREATE INDEX code_sessions_public_session_v2_idx ON code_sessions USING btree (workspace_uuid, session_uuid) WHERE (deleted_at IS NULL);

CREATE INDEX code_sessions_worker_claim_v1_idx ON code_sessions USING btree (worker_claim_requested_at) WHERE ((deleted_at IS NULL) AND (status = 'active'::text) AND ((metadata #>> '{config,worker_transport}'::text[]) = 'claim'::text));

CREATE INDEX code_sessions_worker_lease_expiry_v1_idx ON code_sessions USING btree (worker_lease_expires_at) WHERE ((deleted_at IS NULL) AND (worker_lease_expires_at IS NOT NULL));

CREATE UNIQUE INDEX console_api_keys_api_key_ref_uuid_key ON console_api_keys USING btree (api_key_ref_uuid);

CREATE INDEX console_api_keys_org_archived_v2_idx ON console_api_keys USING btree (organization_uuid, archived_at);

CREATE INDEX console_api_keys_org_workspace_archived_v2_idx ON console_api_keys USING btree (organization_uuid, workspace_uuid, archived_at);

CREATE INDEX console_api_keys_workspace_created_v2_idx ON console_api_keys USING btree (workspace_uuid, created_at DESC, uuid DESC);

CREATE UNIQUE INDEX deployment_runs_schedule_occurrence_idx ON deployment_runs USING btree (deployment_uuid, scheduled_at) WHERE (trigger_type = 'schedule'::text);

CREATE INDEX deployment_runs_workspace_created_v2_idx ON deployment_runs USING btree (workspace_uuid, created_at DESC, uuid DESC) WHERE (deleted_at IS NULL);

CREATE INDEX deployment_runs_workspace_deployment_created_v2_idx ON deployment_runs USING btree (workspace_uuid, deployment_uuid, created_at DESC, uuid DESC) WHERE (deleted_at IS NULL);

CREATE INDEX deployment_runs_workspace_error_created_v2_idx ON deployment_runs USING btree (workspace_uuid, ((error IS NOT NULL)), created_at DESC, uuid DESC) WHERE (deleted_at IS NULL);

CREATE INDEX deployment_runs_workspace_trigger_created_v2_idx ON deployment_runs USING btree (workspace_uuid, trigger_type, created_at DESC, uuid DESC) WHERE (deleted_at IS NULL);

CREATE INDEX deployments_workspace_active_created_v2_idx ON deployments USING btree (workspace_uuid, created_at DESC, uuid DESC) WHERE ((deleted_at IS NULL) AND (archived_at IS NULL));

CREATE INDEX deployments_workspace_agent_created_v2_idx ON deployments USING btree (workspace_uuid, agent_uuid, created_at DESC, uuid DESC) WHERE (deleted_at IS NULL);

CREATE INDEX deployments_workspace_created_v2_idx ON deployments USING btree (workspace_uuid, created_at DESC, uuid DESC) WHERE (deleted_at IS NULL);

CREATE INDEX deployments_workspace_status_created_v2_idx ON deployments USING btree (workspace_uuid, status, created_at DESC, uuid DESC) WHERE ((deleted_at IS NULL) AND (archived_at IS NULL));

CREATE INDEX env_oauth_flows_status_expires_v1_idx ON env_oauth_flows USING btree (status, expires_at);

CREATE INDEX environment_keys_environment_v2_idx ON environment_keys USING btree (workspace_uuid, environment_uuid) WHERE (status = 'active'::text);

CREATE INDEX environment_sandboxes_live_state_v1_idx ON environment_sandboxes USING btree (state) WHERE (state = ANY (ARRAY['creating'::text, 'running'::text, 'stopping'::text]));

CREATE INDEX environment_sandboxes_work_v2_idx ON environment_sandboxes USING btree (workspace_uuid, work_uuid) WHERE (work_uuid IS NOT NULL);

CREATE INDEX environment_work_environment_created_v2_idx ON environment_work USING btree (workspace_uuid, environment_uuid, created_at DESC, uuid DESC) WHERE (deleted_at IS NULL);

CREATE INDEX environment_work_live_state_v1_idx ON environment_work USING btree (state) WHERE ((deleted_at IS NULL) AND (state = ANY (ARRAY['queued'::text, 'starting'::text, 'active'::text, 'stopping'::text])));

CREATE INDEX environment_work_poll_v2_idx ON environment_work USING btree (workspace_uuid, environment_uuid, state, created_at, uuid) WHERE (deleted_at IS NULL);

CREATE INDEX environment_work_session_v1_idx ON environment_work USING btree (workspace_uuid, session_uuid) WHERE (deleted_at IS NULL);

CREATE INDEX environments_workspace_active_created_v2_idx ON environments USING btree (workspace_uuid, created_at DESC, uuid DESC) WHERE ((deleted_at IS NULL) AND (archived_at IS NULL));

CREATE INDEX environments_workspace_created_v2_idx ON environments USING btree (workspace_uuid, created_at DESC, uuid DESC) WHERE (deleted_at IS NULL);

CREATE UNIQUE INDEX environments_workspace_name_active_v2_key ON environments USING btree (workspace_uuid, name) WHERE (deleted_at IS NULL);

CREATE UNIQUE INDEX evaluation_cases_version_position_idx ON evaluation_cases USING btree (version_uuid, "position") WHERE (deleted_at IS NULL);

CREATE INDEX evaluation_datasets_workspace_created_idx ON evaluation_datasets USING btree (organization_uuid, workspace_uuid, created_at DESC, uuid DESC) WHERE (deleted_at IS NULL);

CREATE INDEX evaluation_rubrics_workspace_created_idx ON evaluation_rubrics USING btree (organization_uuid, workspace_uuid, created_at DESC, uuid DESC) WHERE (deleted_at IS NULL);

CREATE INDEX evaluation_task_items_running_idx ON evaluation_task_items USING btree (updated_at, uuid) WHERE (status = 'running'::text);

CREATE INDEX evaluation_task_items_session_idx ON evaluation_task_items USING btree (organization_uuid, workspace_uuid, session_external_id) WHERE (session_external_id <> ''::text);

CREATE INDEX evaluation_task_items_task_idx ON evaluation_task_items USING btree (task_uuid, round, "position");

CREATE INDEX evaluation_task_items_unstarted_idx ON evaluation_task_items USING btree (updated_at, uuid) WHERE ((status = 'pending'::text) OR ((status = 'running'::text) AND (session_external_id = ''::text)));

CREATE INDEX evaluation_task_scores_task_idx ON evaluation_task_scores USING btree (organization_uuid, workspace_uuid, task_uuid);

CREATE INDEX evaluation_tasks_running_idx ON evaluation_tasks USING btree (updated_at, uuid) WHERE (status = 'running'::text);

CREATE INDEX evaluation_tasks_workspace_created_idx ON evaluation_tasks USING btree (organization_uuid, workspace_uuid, created_at DESC, uuid DESC);

CREATE INDEX event_payload_blobs_cleanup_idx ON event_payload_blobs USING btree (updated_at, uuid);

CREATE INDEX external_keys_organization_created_v1_idx ON external_keys USING btree (organization_uuid, created_at DESC, uuid DESC) WHERE (deleted_at IS NULL);

CREATE INDEX files_workspace_created_v3_idx ON files USING btree (workspace_uuid, created_at DESC, uuid DESC) WHERE (deleted_at IS NULL);

CREATE INDEX files_workspace_scope_v3_idx ON files USING btree (workspace_uuid, scope_id) WHERE ((deleted_at IS NULL) AND (scope_id IS NOT NULL));

CREATE INDEX filestore_filesystems_workspace_code_session_active_v3_idx ON filestore_filesystems USING btree (workspace_uuid, code_session_uuid) WHERE ((deleted_at IS NULL) AND (code_session_uuid IS NOT NULL));

CREATE UNIQUE INDEX filestore_filesystems_workspace_session_active_v4_key ON filestore_filesystems USING btree (workspace_uuid, session_uuid) WHERE (deleted_at IS NULL);

CREATE UNIQUE INDEX identities_subject_v1_idx ON identities USING btree (organization_uuid, workspace_uuid, namespace, external_subject_id) WHERE (deleted_at IS NULL);

CREATE INDEX identities_workspace_v1_idx ON identities USING btree (workspace_uuid, external_id DESC) WHERE (deleted_at IS NULL);

CREATE UNIQUE INDEX identity_actor_links_personal_identity_idx ON identity_actor_links USING btree (identity_uuid) WHERE personal;

CREATE UNIQUE INDEX identity_configs_active_v1_idx ON identity_configs USING btree (workspace_uuid, identity_uuid, agent_external_id) WHERE (status = 'active'::text);

CREATE INDEX idx_workbench_prompts_org_deleted ON workbench_prompts USING btree (organization_uuid, deleted_at);

CREATE INDEX jobs_ready_v2_idx ON jobs USING btree (status, run_after, created_at);

CREATE INDEX jobs_type_ready_v1_idx ON jobs USING btree (type, status, run_after, created_at);

CREATE INDEX llm_providers_organization_created_idx ON llm_providers USING btree (organization_uuid, created_at, uuid);

CREATE INDEX mcp_oauth_flows_pending_v1_idx ON mcp_oauth_flows USING btree (external_id, expires_at) WHERE (status = 'pending'::text);

CREATE INDEX mcp_servers_workspace_created_page ON mcp_servers USING btree (workspace_uuid, created_at DESC, uuid DESC) WHERE (deleted_at IS NULL);

CREATE UNIQUE INDEX mcp_servers_workspace_endpoint_unique ON mcp_servers USING btree (workspace_uuid, transport_type, endpoint_url) WHERE (deleted_at IS NULL);

CREATE UNIQUE INDEX mcp_servers_workspace_name_unique ON mcp_servers USING btree (workspace_uuid, name) WHERE (deleted_at IS NULL);

CREATE INDEX mcp_tunnel_certificates_tunnel_created_v1_idx ON mcp_tunnel_certificates USING btree (tunnel_uuid, created_at DESC, uuid DESC);

CREATE UNIQUE INDEX mcp_tunnel_token_versions_one_active_v1_idx ON mcp_tunnel_token_versions USING btree (tunnel_uuid) WHERE ((retired_at IS NULL) AND (archived_at IS NULL));

CREATE INDEX mcp_tunnel_token_versions_tunnel_created_v1_idx ON mcp_tunnel_token_versions USING btree (tunnel_uuid, created_at DESC, uuid DESC);

CREATE INDEX mcp_tunnels_workspace_created_v1_idx ON mcp_tunnels USING btree (organization_uuid, workspace_uuid, created_at DESC, uuid DESC);

CREATE INDEX memories_store_created_v2_idx ON memories USING btree (workspace_uuid, memory_store_uuid, created_at DESC, uuid DESC) WHERE (deleted_at IS NULL);

CREATE UNIQUE INDEX memories_store_path_active_v2_key ON memories USING btree (memory_store_uuid, path) WHERE (deleted_at IS NULL);

CREATE INDEX memories_store_path_v2_idx ON memories USING btree (workspace_uuid, memory_store_uuid, path, uuid) WHERE (deleted_at IS NULL);

CREATE INDEX memories_store_updated_v2_idx ON memories USING btree (workspace_uuid, memory_store_uuid, updated_at DESC, uuid DESC) WHERE (deleted_at IS NULL);

CREATE INDEX memory_stores_workspace_active_created_v2_idx ON memory_stores USING btree (workspace_uuid, created_at DESC, uuid DESC) WHERE ((deleted_at IS NULL) AND (archived_at IS NULL));

CREATE INDEX memory_stores_workspace_created_v2_idx ON memory_stores USING btree (workspace_uuid, created_at DESC, uuid DESC) WHERE (deleted_at IS NULL);

CREATE INDEX memory_versions_memory_created_v2_idx ON memory_versions USING btree (workspace_uuid, memory_uuid, created_at DESC, uuid DESC);

CREATE INDEX memory_versions_store_api_key_created_v2_idx ON memory_versions USING btree (workspace_uuid, memory_store_uuid, created_by_api_key_uuid, created_at DESC, uuid DESC) WHERE (created_by_api_key_uuid IS NOT NULL);

CREATE INDEX memory_versions_store_created_v2_idx ON memory_versions USING btree (workspace_uuid, memory_store_uuid, created_at DESC, uuid DESC);

CREATE INDEX memory_versions_store_operation_created_v2_idx ON memory_versions USING btree (workspace_uuid, memory_store_uuid, operation, created_at DESC, uuid DESC);

CREATE INDEX memory_versions_store_session_created_v2_idx ON memory_versions USING btree (workspace_uuid, memory_store_uuid, created_by_session_id, created_at DESC, uuid DESC) WHERE (created_by_session_id IS NOT NULL);

CREATE INDEX message_batch_requests_batch_index_v2_idx ON message_batch_requests USING btree (message_batch_uuid, request_index);

CREATE INDEX message_batch_requests_batch_status_v2_idx ON message_batch_requests USING btree (message_batch_uuid, status);

CREATE INDEX message_batch_requests_workspace_batch_v2_idx ON message_batch_requests USING btree (workspace_uuid, message_batch_uuid);

CREATE INDEX message_batches_expiry_sweep_v1_idx ON message_batches USING btree (expires_at) WHERE ((deleted_at IS NULL) AND (processing_status = ANY (ARRAY['in_progress'::text, 'canceling'::text])));

CREATE INDEX message_batches_results_expiry_v1_idx ON message_batches USING btree (created_at) WHERE ((deleted_at IS NULL) AND (results_s3_key IS NOT NULL));

CREATE INDEX message_batches_workspace_created_v2_idx ON message_batches USING btree (workspace_uuid, created_at DESC, uuid DESC) WHERE (deleted_at IS NULL);

CREATE INDEX message_batches_workspace_status_v2_idx ON message_batches USING btree (workspace_uuid, processing_status, created_at DESC) WHERE (deleted_at IS NULL);

CREATE INDEX organization_invites_org_created_v1_idx ON organization_invites USING btree (organization_uuid, invited_at DESC, uuid DESC);

CREATE INDEX platform_oauth_providers_created_v1_idx ON platform_oauth_providers USING btree (created_at DESC, id DESC);

CREATE UNIQUE INDEX platform_oauth_providers_custom_name_key ON platform_oauth_providers USING btree (name) WHERE ((builtin_key IS NULL) AND (workspace_uuid IS NULL));

CREATE INDEX sandbox_tool_calls_deadline ON sandbox_tool_calls USING btree (deadline_at) WHERE (state = 'pending'::text);

CREATE INDEX sandbox_tool_calls_finalizing ON sandbox_tool_calls USING btree (finalize_until) WHERE (state = 'finalizing'::text);

CREATE INDEX sandbox_tool_calls_lease ON sandbox_tool_calls USING btree (lease_expires_at) WHERE (state = ANY (ARRAY['dispatched'::text, 'running'::text, 'cancel_requested'::text]));

CREATE INDEX sandbox_tool_calls_pending ON sandbox_tool_calls USING btree (code_session_uuid, id) WHERE (state = 'pending'::text);

CREATE INDEX session_activity_status_idx ON session_events USING btree (workspace_uuid, session_uuid, ((payload ->> 'session_thread_id'::text)), id) WHERE ((deleted_at IS NULL) AND (event_type = ANY (ARRAY['session.thread_status_running'::text, 'session.thread_status_idle'::text, 'session.thread_status_rescheduled'::text, 'session.thread_status_terminated'::text])));

CREATE INDEX session_events_first_user_message_idx ON session_events USING btree (workspace_uuid, session_external_id, thread_uuid, id) WHERE ((event_type = 'user.message'::text) AND (deleted_at IS NULL));

CREATE INDEX session_events_payload_blob_idx ON session_events USING btree (payload_blob_uuid) WHERE ((payload_blob_uuid IS NOT NULL) AND (deleted_at IS NULL));

CREATE INDEX session_events_processed_order_idx ON session_events USING btree (workspace_uuid, session_external_id, processed_at, id) WHERE (deleted_at IS NULL);

CREATE INDEX session_events_session_created_v2_idx ON session_events USING btree (workspace_uuid, session_uuid, created_at, uuid) WHERE (deleted_at IS NULL);

CREATE INDEX session_events_thread_created_v2_idx ON session_events USING btree (workspace_uuid, session_uuid, thread_uuid, created_at, uuid) WHERE ((deleted_at IS NULL) AND (thread_uuid IS NOT NULL));

CREATE INDEX session_events_type_created_v2_idx ON session_events USING btree (workspace_uuid, event_type, created_at, uuid) WHERE (deleted_at IS NULL);

CREATE INDEX session_identity_bindings_identity_v1_idx ON session_identity_bindings USING btree (workspace_uuid, identity_uuid, created_at DESC);

CREATE INDEX session_resources_active_source_file_idx ON session_resources USING btree (workspace_uuid, source_file_uuid) WHERE ((source_file_uuid IS NOT NULL) AND (deleted_at IS NULL));

CREATE INDEX session_resources_catalog_created_v1_idx ON session_resources USING btree (workspace_uuid, session_uuid, created_at DESC, id DESC) WHERE ((deleted_at IS NULL) AND (resource_type = 'file'::text) AND (path IS NOT NULL));

CREATE INDEX session_resources_expires_v1_idx ON session_resources USING btree (expires_at, id) WHERE ((deleted_at IS NULL) AND (expires_at IS NOT NULL));

CREATE INDEX session_resources_file_uuid_active_v1_idx ON session_resources USING btree (workspace_uuid, file_uuid) WHERE ((deleted_at IS NULL) AND (file_uuid IS NOT NULL));

CREATE UNIQUE INDEX session_resources_input_file_idx ON session_resources USING btree (file_uuid) WHERE (source_file_uuid IS NOT NULL);

CREATE INDEX session_resources_memory_store_v3_idx ON session_resources USING btree (workspace_uuid, memory_store_uuid) WHERE ((deleted_at IS NULL) AND (resource_type = 'memory_store'::text));

CREATE UNIQUE INDEX session_resources_owned_file_uuid_v2_key ON session_resources USING btree (workspace_uuid, file_uuid) WHERE ((resource_type = 'file'::text) AND (file_ownership = 'owned'::text));

CREATE INDEX session_resources_public_created_v2_idx ON session_resources USING btree (workspace_uuid, session_uuid, created_at DESC, uuid DESC) WHERE ((deleted_at IS NULL) AND (resource_type = ANY (ARRAY['file'::text, 'github_repository'::text, 'memory_store'::text])));

CREATE INDEX session_resources_session_created_v2_idx ON session_resources USING btree (workspace_uuid, session_uuid, created_at DESC, uuid DESC) WHERE (deleted_at IS NULL);

CREATE INDEX session_resources_session_parent_path_active_v1_idx ON session_resources USING btree (workspace_uuid, session_uuid, parent_path, path, id) WHERE ((deleted_at IS NULL) AND (path IS NOT NULL));

CREATE UNIQUE INDEX session_resources_session_path_active_v1_key ON session_resources USING btree (workspace_uuid, session_uuid, path) WHERE ((deleted_at IS NULL) AND (path IS NOT NULL));

CREATE INDEX session_threads_session_created_v2_idx ON session_threads USING btree (workspace_uuid, session_uuid, created_at DESC, uuid DESC) WHERE (deleted_at IS NULL);

CREATE INDEX sessions_brain_image_cleanup ON sessions USING btree (uuid, workspace_uuid) WHERE (deleted_at IS NOT NULL);

CREATE INDEX sessions_identity_v1_idx ON sessions USING btree (workspace_uuid, identity_uuid) WHERE ((identity_uuid IS NOT NULL) AND (deleted_at IS NULL));

CREATE INDEX sessions_live_status_v1_idx ON sessions USING btree (status, updated_at) WHERE ((deleted_at IS NULL) AND (archived_at IS NULL) AND (status = ANY (ARRAY['running'::text, 'rescheduling'::text])));

CREATE INDEX sessions_workspace_agent_created_v2_idx ON sessions USING btree (workspace_uuid, agent_uuid, agent_version, created_at DESC, uuid DESC) WHERE (deleted_at IS NULL);

CREATE INDEX sessions_workspace_created_v2_idx ON sessions USING btree (workspace_uuid, created_at DESC, uuid DESC) WHERE (deleted_at IS NULL);

CREATE INDEX sessions_workspace_deployment_created_v2_idx ON sessions USING btree (workspace_uuid, deployment_uuid, created_at DESC, uuid DESC) WHERE ((deleted_at IS NULL) AND (deployment_uuid IS NOT NULL));

CREATE INDEX sessions_workspace_status_created_v2_idx ON sessions USING btree (workspace_uuid, status, created_at DESC, uuid DESC) WHERE (deleted_at IS NULL);

CREATE INDEX skill_versions_skill_created_v2_idx ON skill_versions USING btree (skill_uuid, created_at DESC, uuid DESC) WHERE (deleted_at IS NULL);

CREATE INDEX skill_versions_workspace_skill_v2_idx ON skill_versions USING btree (workspace_uuid, skill_uuid, version) WHERE (deleted_at IS NULL);

CREATE INDEX skills_workspace_created_v2_idx ON skills USING btree (workspace_uuid, created_at DESC, uuid DESC) WHERE (deleted_at IS NULL);

CREATE INDEX skills_workspace_display_title_active_key ON skills USING btree (workspace_uuid, display_title) WHERE (deleted_at IS NULL);

CREATE UNIQUE INDEX telemetry_destination_workspaces_key ON telemetry_destination_workspaces USING btree (destination_uuid, workspace_uuid);

CREATE INDEX telemetry_destination_workspaces_workspace_idx ON telemetry_destination_workspaces USING btree (organization_uuid, workspace_uuid);

CREATE INDEX telemetry_destinations_organization_active_idx ON telemetry_destinations USING btree (organization_uuid, created_at) WHERE (deleted_at IS NULL);

CREATE UNIQUE INDEX telemetry_destinations_organization_external_id_key ON telemetry_destinations USING btree (organization_uuid, external_id);

CREATE INDEX transcript_archives_cleanup_v1_idx ON transcript_archives USING btree (updated_at, uuid);

CREATE UNIQUE INDEX transcript_archives_range_v1_key ON transcript_archives USING btree (code_session_uuid, from_sequence_num) WHERE (state <> 'deleting'::text);

CREATE INDEX transcript_archives_session_v1_idx ON transcript_archives USING btree (workspace_uuid, code_session_external_id, from_sequence_num);

CREATE INDEX usage_records_scope_time ON usage_records USING btree (organization_uuid, workspace_uuid, ended_at);

CREATE INDEX usage_records_session_time ON usage_records USING btree (workspace_uuid, session_uuid, ended_at);

CREATE INDEX vault_credentials_vault_active_created_v2_idx ON vault_credentials USING btree (workspace_uuid, vault_uuid, created_at DESC, uuid DESC) WHERE ((deleted_at IS NULL) AND (archived_at IS NULL));

CREATE INDEX vault_credentials_vault_created_v2_idx ON vault_credentials USING btree (workspace_uuid, vault_uuid, created_at DESC, uuid DESC) WHERE (deleted_at IS NULL);

CREATE UNIQUE INDEX vault_credentials_vault_key_active_v2_key ON vault_credentials USING btree (vault_uuid, credential_key) WHERE ((deleted_at IS NULL) AND (archived_at IS NULL));

CREATE INDEX vaults_workspace_active_created_v2_idx ON vaults USING btree (workspace_uuid, created_at DESC, uuid DESC) WHERE ((deleted_at IS NULL) AND (archived_at IS NULL));

CREATE INDEX vaults_workspace_created_v2_idx ON vaults USING btree (workspace_uuid, created_at DESC, uuid DESC) WHERE (deleted_at IS NULL);

CREATE INDEX webhook_endpoints_workspace_created_v2_idx ON webhook_endpoints USING btree (workspace_uuid, created_at DESC, uuid DESC) WHERE (deleted_at IS NULL);

CREATE INDEX webhook_endpoints_workspace_status_v2_idx ON webhook_endpoints USING btree (workspace_uuid, status, created_at DESC) WHERE (deleted_at IS NULL);

CREATE UNIQUE INDEX workbench_evaluations_org_evaluation_key ON workbench_evaluations USING btree (organization_uuid, evaluation_uuid);

CREATE INDEX workbench_evaluations_revision_created_v2_idx ON workbench_evaluations USING btree (revision_ref_uuid, created_at, uuid);

CREATE UNIQUE INDEX workbench_evaluations_uuid_key ON workbench_evaluations USING btree (uuid);

CREATE INDEX workbench_generated_test_cases_org_created_v2_idx ON workbench_generated_test_cases USING btree (organization_uuid, created_at, uuid);

CREATE UNIQUE INDEX workbench_generated_test_cases_uuid_key ON workbench_generated_test_cases USING btree (uuid);

CREATE UNIQUE INDEX workbench_prompt_kv_org_prompt_key_key ON workbench_prompt_kv USING btree (organization_uuid, prompt_ref_uuid, key);

CREATE UNIQUE INDEX workbench_prompt_kv_uuid_key ON workbench_prompt_kv USING btree (uuid);

CREATE UNIQUE INDEX workbench_prompt_revisions_org_prompt_revision_key ON workbench_prompt_revisions USING btree (organization_uuid, prompt_ref_uuid, revision_uuid);

CREATE INDEX workbench_prompt_revisions_prompt_created_v2_idx ON workbench_prompt_revisions USING btree (prompt_ref_uuid, created_at DESC, uuid DESC);

CREATE UNIQUE INDEX workbench_prompt_revisions_uuid_key ON workbench_prompt_revisions USING btree (uuid);

CREATE UNIQUE INDEX workbench_prompts_org_prompt_key ON workbench_prompts USING btree (organization_uuid, prompt_uuid);

CREATE UNIQUE INDEX workbench_prompts_uuid_key ON workbench_prompts USING btree (uuid);

CREATE INDEX workbench_prompts_workspace_updated_v2_idx ON workbench_prompts USING btree (workspace_uuid, updated_at DESC, uuid DESC) WHERE (deleted_at IS NULL);

CREATE UNIQUE INDEX workspace_oauth_providers_name_key ON platform_oauth_providers USING btree (workspace_uuid, name) WHERE (workspace_uuid IS NOT NULL);



CREATE TRIGGER sandbox_tool_call_retirement AFTER UPDATE OF state ON environment_sandboxes FOR EACH ROW EXECUTE FUNCTION retire_sandbox_tool_calls();


--
--


CREATE TABLE workspace_settings (
    project_uuid uuid NOT NULL,
    project_id text NOT NULL,
    organization_uuid uuid NOT NULL,
    archived_at timestamp with time zone,
    display_color text DEFAULT '#6C5BB9'::text NOT NULL,
    data_residency jsonb DEFAULT '{"workspace_geo": "us", "default_inference_geo": "global", "allowed_inference_geos": "unrestricted"}'::jsonb NOT NULL,
    compartment_id text DEFAULT (gen_random_uuid())::text NOT NULL,
    external_key_id text,
    tags jsonb DEFAULT '{}'::jsonb NOT NULL,
    is_default boolean DEFAULT false NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT workspace_settings_pkey PRIMARY KEY (project_uuid)
);

CREATE UNIQUE INDEX workspace_settings_project_id_key ON workspace_settings USING btree (project_id);

CREATE UNIQUE INDEX workspace_settings_org_default_key ON workspace_settings USING btree (organization_uuid) WHERE is_default;

CREATE TABLE organization_settings (
    organization_uuid uuid NOT NULL,
    organization_id text NOT NULL,
    settings jsonb DEFAULT '{}'::jsonb NOT NULL,
    profile jsonb DEFAULT '{}'::jsonb NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT organization_settings_pkey PRIMARY KEY (organization_uuid)
);

CREATE UNIQUE INDEX organization_settings_organization_id_key ON organization_settings USING btree (organization_id);

CREATE TABLE oma_session_costs (
    session_id text NOT NULL,
    session_uuid uuid,
    organization_uuid uuid,
    project_uuid uuid,
    user_uuid uuid,
    api_key_uuid uuid,
    organization_id text NOT NULL,
    project_id text NOT NULL,
    user_id text NOT NULL,
    api_key_id text,
    llm_cost_cents bigint DEFAULT 0 NOT NULL,
    input_tokens bigint DEFAULT 0 NOT NULL,
    output_tokens bigint DEFAULT 0 NOT NULL,
    sandbox_duration_seconds double precision DEFAULT 0 NOT NULL,
    sandbox_duration_cost_cents bigint DEFAULT 0 NOT NULL,
    sandbox_storage_gib_seconds double precision DEFAULT 0 NOT NULL,
    sandbox_storage_cost_cents bigint DEFAULT 0 NOT NULL,
    total_cost_cents bigint DEFAULT 0 NOT NULL,
    started_at timestamp with time zone,
    ended_at timestamp with time zone,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT oma_session_costs_pkey PRIMARY KEY (session_id)
);

CREATE INDEX oma_session_costs_project_started_idx ON oma_session_costs USING btree (organization_id, project_id, started_at DESC);

ALTER TABLE environments ADD COLUMN IF NOT EXISTS resolved_build_job_id bigint;

ALTER TABLE environments ADD COLUMN IF NOT EXISTS resolved_packages jsonb;

CREATE VIEW organizations AS
SELECT
    hashtextextended(o.id, 0) AS id,
    o.uuid,
    o.id AS external_id,
    o.name,
    o.is_personal,
    o.created_at,
    o.updated_at,
    COALESCE(s.settings, '{"default_workspace_settings": {"enable_api_keys": true}}'::jsonb) AS settings,
    COALESCE(s.profile, '{}'::jsonb) AS profile,
    1::bigint AS management_version,
    COALESCE((s.settings->>'creation_account_uuid')::uuid, NULL) AS creation_account_uuid,
    s.settings->>'creation_idempotency_key' AS creation_idempotency_key,
    s.settings->>'creation_request_hash' AS creation_request_hash
FROM public.organization o
LEFT JOIN organization_settings s ON s.organization_uuid = o.uuid;

CREATE VIEW workspaces AS
SELECT
    hashtextextended(p.id, 0) AS id,
    p.uuid,
    p.id AS external_id,
    o.uuid AS organization_uuid,
    p.name,
    p.created_at,
    p.updated_at,
    s.archived_at,
    COALESCE(s.compartment_id, p.uuid::text) AS compartment_id,
    COALESCE(s.display_color, '#6C5BB9'::text) AS display_color,
    COALESCE(s.data_residency, '{"workspace_geo": "us", "default_inference_geo": "global", "allowed_inference_geos": "unrestricted"}'::jsonb) AS data_residency,
    s.external_key_id,
    COALESCE(s.tags, '{}'::jsonb) AS tags,
    (
        COALESCE(s.is_default, false)
        OR (
            COALESCE(p.status, 'active') = 'active'
            AND NOT EXISTS (
                SELECT 1
                FROM workspace_settings d
                WHERE d.organization_uuid = o.uuid
                  AND d.is_default
                  AND d.archived_at IS NULL
            )
            AND p.id = (
                SELECT p2.id
                FROM public.project p2
                LEFT JOIN workspace_settings s2 ON s2.project_uuid = p2.uuid
                WHERE p2.organization_id = p.organization_id
                  AND COALESCE(p2.status, 'active') = 'active'
                  AND s2.archived_at IS NULL
                ORDER BY p2.created_at ASC, p2.id ASC
                LIMIT 1
            )
        )
    ) AS is_default
FROM public.project p
JOIN public.organization o ON o.id = p.organization_id
LEFT JOIN workspace_settings s ON s.project_uuid = p.uuid;

CREATE VIEW users AS
SELECT
    hashtextextended(uo.id, 0) AS id,
    uo.uuid,
    u.id AS external_id,
    u.email,
    COALESCE(u.name, ''::text) AS name,
    CASE WHEN uo.role IN ('owner', 'admin') THEN 'admin' ELSE 'user' END AS role,
    uo.created_at AS added_at,
    uo.updated_at,
    NULL::timestamptz AS deleted_at,
    o.uuid AS organization_uuid,
    false AS registration_identity
FROM public.user_organization uo
JOIN public."user" u ON u.id = uo.user_id
JOIN public.organization o ON o.id = uo.organization_id;

CREATE VIEW api_keys AS
SELECT
    hashtextextended(a.id, 0) AS id,
    a.uuid,
    a.id AS external_id,
    encode(public.digest(a.token, 'sha256'), 'hex') AS key_hash,
    COALESCE(a.status, 'active') AS status,
    a.created_at,
    a.updated_at,
    a.description AS name,
    right(a.token, 4) AS partial_key_hint,
    NULL::timestamptz AS expires_at,
    p.uuid AS workspace_uuid,
    uo.uuid AS created_by_user_uuid,
    uo.uuid AS runtime_user_uuid
FROM public.api_key a
JOIN public.project p ON p.id = a.project_id
LEFT JOIN public.user_organization uo ON uo.user_id = a.created_by AND uo.organization_id = p.organization_id
WHERE COALESCE(p.status, 'active') = 'active';

CREATE VIEW workspace_members AS
SELECT
    hashtextextended(uo.id || ':' || p.id, 0) AS id,
    md5(uo.id || ':' || p.id)::uuid AS uuid,
    uo.id || ':' || p.id AS external_id,
    p.id AS workspace_external_id,
    u.id AS user_external_id,
    CASE WHEN uo.role IN ('owner', 'admin') THEN 'workspace_admin' ELSE 'workspace_user' END AS workspace_role,
    LEAST(uo.created_at, p.created_at) AS created_at,
    GREATEST(uo.updated_at, p.updated_at) AS updated_at,
    NULL::timestamptz AS deleted_at,
    o.uuid AS organization_uuid,
    p.uuid AS workspace_uuid,
    uo.uuid AS user_uuid
FROM public.user_organization uo
JOIN public."user" u ON u.id = uo.user_id
JOIN public.organization o ON o.id = uo.organization_id
JOIN public.project p ON p.organization_id = o.id;


CREATE OR REPLACE FUNCTION oma_write_organization() RETURNS trigger
LANGUAGE plpgsql AS $$
DECLARE
    org_id text;
    org_uuid uuid;
BEGIN
    IF TG_OP = 'DELETE' THEN
        RETURN OLD;
    END IF;
    org_uuid := COALESCE(NEW.uuid, gen_random_uuid());
    org_id := COALESCE(NULLIF(NEW.external_id, ''), 'org_' || replace(org_uuid::text, '-', ''));
    IF TG_OP = 'INSERT' THEN
        INSERT INTO public."organization" (id, uuid, name, billing_email, is_personal)
        VALUES (org_id, org_uuid, NEW.name, COALESCE(NEW.settings->>'billing_email', ''), COALESCE(NEW.is_personal, false))
        ON CONFLICT (id) DO UPDATE SET name = EXCLUDED.name, updated_at = NOW();
        INSERT INTO organization_settings (organization_uuid, organization_id, settings, profile)
        VALUES (org_uuid, org_id, COALESCE(NEW.settings, '{}'::jsonb) || jsonb_strip_nulls(jsonb_build_object(
            'creation_account_uuid', NEW.creation_account_uuid,
            'creation_idempotency_key', NEW.creation_idempotency_key,
            'creation_request_hash', NEW.creation_request_hash
        )), COALESCE(NEW.profile, '{}'::jsonb))
        ON CONFLICT (organization_uuid) DO UPDATE SET settings = EXCLUDED.settings, profile = EXCLUDED.profile, updated_at = NOW();
    ELSE
        UPDATE public."organization"
        SET name = COALESCE(NEW.name, name), updated_at = NOW()
        WHERE uuid = org_uuid;
        INSERT INTO organization_settings (organization_uuid, organization_id, settings, profile)
        VALUES (org_uuid, org_id, COALESCE(NEW.settings, '{}'::jsonb) || jsonb_strip_nulls(jsonb_build_object(
            'creation_account_uuid', NEW.creation_account_uuid,
            'creation_idempotency_key', NEW.creation_idempotency_key,
            'creation_request_hash', NEW.creation_request_hash
        )), COALESCE(NEW.profile, '{}'::jsonb))
        ON CONFLICT (organization_uuid) DO UPDATE
        SET settings = CASE WHEN NEW.settings IS NULL THEN organization_settings.settings ELSE (NEW.settings || jsonb_strip_nulls(jsonb_build_object(
            'creation_account_uuid', NEW.creation_account_uuid,
            'creation_idempotency_key', NEW.creation_idempotency_key,
            'creation_request_hash', NEW.creation_request_hash
        ))) END,
            profile = CASE WHEN NEW.profile IS NULL THEN organization_settings.profile ELSE NEW.profile END,
            updated_at = NOW();
    END IF;
    NEW.uuid := org_uuid;
    NEW.external_id := org_id;
    NEW.id := hashtextextended(org_id, 0);
    NEW.management_version := 1;
    NEW.created_at := COALESCE(NEW.created_at, NOW());
    NEW.updated_at := NOW();
    RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS oma_write_organization ON organizations;
CREATE TRIGGER oma_write_organization INSTEAD OF INSERT OR UPDATE ON organizations
FOR EACH ROW EXECUTE FUNCTION oma_write_organization();

CREATE OR REPLACE FUNCTION oma_write_workspace() RETURNS trigger
LANGUAGE plpgsql AS $$
DECLARE
    org_id text;
    project_id text;
    project_uuid uuid;
BEGIN
    IF TG_OP = 'DELETE' THEN
        RETURN OLD;
    END IF;
    SELECT o.id INTO org_id FROM public."organization" o WHERE o.uuid = NEW.organization_uuid;
    IF org_id IS NULL THEN
        RAISE EXCEPTION 'organization % does not exist', NEW.organization_uuid;
    END IF;
    project_uuid := COALESCE(NEW.uuid, gen_random_uuid());
    project_id := COALESCE(NULLIF(NEW.external_id, ''), 'project_' || replace(project_uuid::text, '-', ''));
    IF TG_OP = 'INSERT' THEN
        INSERT INTO public."project" (id, uuid, name, organization_id, mode)
        VALUES (project_id, project_uuid, NEW.name, org_id, 'credits')
        ON CONFLICT (id) DO UPDATE SET name = EXCLUDED.name, updated_at = NOW();
        INSERT INTO workspace_settings (project_uuid, project_id, organization_uuid, archived_at, display_color, data_residency, compartment_id, external_key_id, tags, is_default)
        VALUES (project_uuid, project_id, NEW.organization_uuid, NEW.archived_at, COALESCE(NEW.display_color, '#6C5BB9'), COALESCE(NEW.data_residency, '{}'::jsonb), COALESCE(NEW.compartment_id, project_uuid::text), NEW.external_key_id, COALESCE(NEW.tags, '{}'::jsonb), COALESCE(NEW.is_default, false))
        ON CONFLICT ON CONSTRAINT workspace_settings_pkey DO UPDATE SET archived_at = EXCLUDED.archived_at, display_color = EXCLUDED.display_color, data_residency = EXCLUDED.data_residency, external_key_id = EXCLUDED.external_key_id, tags = EXCLUDED.tags, is_default = EXCLUDED.is_default, updated_at = NOW();
    ELSE
        UPDATE public."project" SET name = COALESCE(NEW.name, name), updated_at = NOW() WHERE uuid = project_uuid;
        INSERT INTO workspace_settings (project_uuid, project_id, organization_uuid, archived_at, display_color, data_residency, compartment_id, external_key_id, tags, is_default)
        VALUES (project_uuid, project_id, NEW.organization_uuid, NEW.archived_at, COALESCE(NEW.display_color, '#6C5BB9'), COALESCE(NEW.data_residency, '{}'::jsonb), COALESCE(NEW.compartment_id, project_uuid::text), NEW.external_key_id, COALESCE(NEW.tags, '{}'::jsonb), COALESCE(NEW.is_default, false))
        ON CONFLICT ON CONSTRAINT workspace_settings_pkey DO UPDATE SET archived_at = EXCLUDED.archived_at, display_color = EXCLUDED.display_color, data_residency = EXCLUDED.data_residency, external_key_id = EXCLUDED.external_key_id, tags = EXCLUDED.tags, is_default = EXCLUDED.is_default, updated_at = NOW();
    END IF;
    NEW.uuid := project_uuid;
    NEW.external_id := project_id;
    NEW.id := hashtextextended(project_id, 0);
    NEW.created_at := COALESCE(NEW.created_at, NOW());
    NEW.updated_at := NOW();
    RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS oma_write_workspace ON workspaces;
CREATE TRIGGER oma_write_workspace INSTEAD OF INSERT OR UPDATE ON workspaces
FOR EACH ROW EXECUTE FUNCTION oma_write_workspace();

CREATE OR REPLACE FUNCTION oma_write_user() RETURNS trigger
LANGUAGE plpgsql AS $$
DECLARE
    org_id text;
    user_id text;
    membership_uuid uuid;
    mapped_role text;
BEGIN
    IF TG_OP = 'DELETE' THEN
        DELETE FROM public."user_organization" WHERE uuid = OLD.uuid;
        RETURN OLD;
    END IF;
    SELECT o.id INTO org_id FROM public."organization" o WHERE o.uuid = NEW.organization_uuid;
    IF org_id IS NULL THEN
        RAISE EXCEPTION 'organization % does not exist', NEW.organization_uuid;
    END IF;
    IF TG_OP = 'UPDATE' AND COALESCE(NEW.deleted_at, NEW.updated_at) IS NOT NULL AND NEW.deleted_at IS NOT NULL THEN
        DELETE FROM public."user_organization" WHERE uuid = NEW.uuid;
        RETURN NEW;
    END IF;
    mapped_role := CASE WHEN NEW.role = 'admin' THEN 'admin' ELSE 'developer' END;
    membership_uuid := COALESCE(NEW.uuid, gen_random_uuid());
    user_id := NULLIF(NEW.external_id, '');
    IF user_id IS NOT NULL THEN
        SELECT u.id INTO user_id FROM public."user" u WHERE u.id = user_id;
    END IF;
    IF user_id IS NULL THEN
        SELECT u.id INTO user_id FROM public."user" u WHERE lower(u.email) = lower(NEW.email);
    END IF;
    IF user_id IS NULL THEN
        user_id := COALESCE(NULLIF(NEW.external_id, ''), 'user_' || replace(gen_random_uuid()::text, '-', ''));
        INSERT INTO public."user" (id, uuid, email, name)
        VALUES (user_id, gen_random_uuid(), NEW.email, NEW.name)
        ON CONFLICT (email) DO UPDATE SET name = EXCLUDED.name, updated_at = NOW()
        RETURNING id INTO user_id;
    ELSE
        UPDATE public."user" SET name = COALESCE(NULLIF(NEW.name, ''), name), email = NEW.email, updated_at = NOW() WHERE id = user_id;
    END IF;
    IF TG_OP = 'INSERT' THEN
        INSERT INTO public."user_organization" (id, uuid, user_id, organization_id, role)
        VALUES ('uo_' || replace(gen_random_uuid()::text, '-', ''), membership_uuid, user_id, org_id, mapped_role)
        ON CONFLICT (uuid) DO UPDATE SET role = EXCLUDED.role, updated_at = NOW();
    ELSE
        UPDATE public."user_organization" SET role = mapped_role, updated_at = NOW() WHERE uuid = membership_uuid;
    END IF;
    NEW.uuid := membership_uuid;
    NEW.external_id := user_id;
    NEW.id := hashtextextended(membership_uuid::text, 0);
    NEW.role := CASE WHEN mapped_role IN ('owner', 'admin') THEN 'admin' ELSE 'user' END;
    NEW.added_at := COALESCE(NEW.added_at, NOW());
    NEW.updated_at := NOW();
    RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS oma_write_user ON users;
CREATE TRIGGER oma_write_user INSTEAD OF INSERT OR UPDATE OR DELETE ON users
FOR EACH ROW EXECUTE FUNCTION oma_write_user();


DROP TABLE IF EXISTS llm_providers CASCADE;

-- +goose Down

select 1;
