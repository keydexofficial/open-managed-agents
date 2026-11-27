import { useI18n } from '../../shared/i18n';
import { ButtonLink } from '../../shared/ui/button';
import { Empty, EmptyContent, EmptyHeader, EmptyTitle } from '../../shared/ui/empty';

export function RetiredConsolePage() {
  const { msg } = useI18n();
  return (
    <Empty>
      <EmptyHeader>
        <EmptyTitle>{msg('console.retired.title', 'This page has been retired')}</EmptyTitle>
      </EmptyHeader>
      <EmptyContent>
        <ButtonLink href="/dashboard">{msg('nav.backToApp', 'Back to app')}</ButtonLink>
      </EmptyContent>
    </Empty>
  );
}
