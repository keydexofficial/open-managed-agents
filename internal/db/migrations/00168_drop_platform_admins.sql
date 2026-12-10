-- +goose Up
DROP TABLE IF EXISTS platform_admins;

-- +goose Down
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

ALTER TABLE ONLY platform_admins
    ADD CONSTRAINT platform_admins_account_uuid_key UNIQUE (account_uuid);

ALTER TABLE ONLY platform_admins
    ADD CONSTRAINT platform_admins_pkey PRIMARY KEY (id);

ALTER TABLE ONLY platform_admins
    ADD CONSTRAINT platform_admins_uuid_key UNIQUE (uuid);
