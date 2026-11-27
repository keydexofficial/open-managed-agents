//go:build integration

package db

import "context"

const sharedTenancySchemaSQL = `
create table if not exists public."organization" (
    id text primary key,
    uuid uuid not null unique default gen_random_uuid(),
    name text not null,
    billing_email text not null default '',
    is_personal boolean not null default false,
    created_at timestamptz not null default now(),
    updated_at timestamptz not null default now()
);
create table if not exists public."project" (
    id text primary key,
    uuid uuid not null unique default gen_random_uuid(),
    name text not null,
    organization_id text not null,
    mode text not null default 'hybrid',
    status text default 'active',
    created_at timestamptz not null default now(),
    updated_at timestamptz not null default now()
);
create table if not exists public."user" (
    id text primary key,
    uuid uuid not null unique default gen_random_uuid(),
    name text,
    email text not null unique,
    created_at timestamptz not null default now(),
    updated_at timestamptz not null default now()
);
create table if not exists public."user_organization" (
    id text primary key,
    uuid uuid not null unique default gen_random_uuid(),
    user_id text not null,
    organization_id text not null,
    role text not null default 'owner',
    created_at timestamptz not null default now(),
    updated_at timestamptz not null default now()
);
create table if not exists public."api_key" (
    id text primary key,
    uuid uuid not null unique default gen_random_uuid(),
    token text not null unique,
    description text not null default '',
    status text default 'active',
    project_id text not null,
    created_by text not null,
    created_at timestamptz not null default now(),
    updated_at timestamptz not null default now()
);
`

func (d *DB) EnsureSharedTenancySchema(ctx context.Context) error {
	standardDB := newStandardDB(d.pool)
	defer standardDB.Close()
	_, err := standardDB.ExecContext(ctx, sharedTenancySchemaSQL)
	return err
}
