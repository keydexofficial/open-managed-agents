import { EnterOrganizationButton } from './EnterOrganizationButton';
import { useI18n } from '../../shared/i18n';
import { Link, useParams } from '@tanstack/react-router';
import { useQuery } from '@tanstack/react-query';
import { Button } from '../../shared/ui/button';
import { usePlatformAdmin } from './context';
import type { Organization } from './types';

export function OrganizationDetailPage() {
  const { organizationUuid } = useParams({ from: '/platform-admin/organizations/$organizationUuid' });
  const { msg } = useI18n();
  const { client } = usePlatformAdmin();
  const query = useQuery({
    queryKey: ['platform-admin', 'organization', organizationUuid],
    queryFn: ({ signal }) => client.request<Organization>(`/organizations/${organizationUuid}`, { signal }),
  });
  if (query.isPending)
    return <p role="status">{msg('platformAdmin.loadingOrganizationDetails', 'Loading organization details…')}</p>;
  if (query.isError)
    return (
      <div role="alert">
        {msg(
          'platformAdmin.theOrganizationDoesNotExistOrCannotBeLoaded',
          'The organization does not exist or cannot be loaded right now.',
        )}
        <Button variant="outline" onClick={() => void query.refetch()}>
          {msg('platformAdmin.retry', 'Retry')}
        </Button>
        <Link to="/platform-admin">{msg('platformAdmin.backToOrganizations', 'Back to organizations')}</Link>
      </div>
    );
  const organization = query.data;
  return (
    <section className="space-y-8">
      <header className="flex flex-wrap items-start justify-between gap-4">
        <div className="min-w-0 space-y-3">
          <h1 className="text-2xl font-semibold [overflow-wrap:anywhere]">{organization.name}</h1>
          <p className="break-all text-sm text-muted-foreground">{organization.uuid}</p>
          <dl className="flex flex-wrap gap-x-4 gap-y-2 text-sm">
            {[
              [msg('platformAdmin.administrators', 'Administrators'), organization.admin_count],
              [msg('platformAdmin.members', 'Members'), organization.member_count],
              [msg('platformAdmin.workspaces', 'Workspaces'), organization.workspace_count],
            ].map(([label, count]) => (
              <div key={label} className="flex gap-2">
                <dt className="text-muted-foreground">{label}</dt>
                <dd>{count}</dd>
              </div>
            ))}
          </dl>
        </div>
        <EnterOrganizationButton organizationUuid={organizationUuid} />
      </header>
      <dl className="grid gap-2 text-sm sm:grid-cols-2">
        <div>
          <dt className="text-muted-foreground">{msg('platformAdmin.website', 'Website')}</dt>
          <dd>{organization.website || msg('platformAdmin.notProvided', 'Not provided')}</dd>
        </div>
        <div>
          <dt className="text-muted-foreground">{msg('platformAdmin.industry', 'Industry')}</dt>
          <dd>{organization.industry || msg('platformAdmin.notProvided', 'Not provided')}</dd>
        </div>
      </dl>
    </section>
  );
}
