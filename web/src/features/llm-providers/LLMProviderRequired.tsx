import { productIcons } from '@/shared/icons/product-icons';

import { useI18n } from '../../shared/i18n';
import { Empty, EmptyDescription, EmptyHeader, EmptyMedia, EmptyTitle } from '../../shared/ui/empty';

type LLMProviderRequiredProps = {
  compact?: boolean;
};

export function LLMProviderRequired({ compact = false }: LLMProviderRequiredProps) {
  const { msg } = useI18n();

  return (
    <Empty
      data-testid="llm-provider-required"
      className={compact ? 'min-h-[220px] p-4' : 'min-h-[320px] max-w-xl border-0'}
    >
      <EmptyHeader>
        <EmptyMedia variant="icon">
          <productIcons.models aria-hidden />
        </EmptyMedia>
        <EmptyTitle className="text-base">{msg('llmModels.requiredTitle', 'No models configured')}</EmptyTitle>
        <EmptyDescription>
          {msg(
            'llmModels.managedByLangRouter',
            'Models are provided by LangRouter. Contact your LangRouter administrator if no models are available.',
          )}
        </EmptyDescription>
      </EmptyHeader>
    </Empty>
  );
}
