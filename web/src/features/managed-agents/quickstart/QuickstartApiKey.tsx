import { KeyRound } from 'lucide-react';
import { useI18n } from '../../../shared/i18n';
import { quickstartCopy } from './copy';

export function QuickstartApiKey(_props: { workspaceID: string }) {
  const { locale } = useI18n();
  const text = quickstartCopy(locale);
  return (
    <div className="space-y-2">
      <h2 className="font-semibold">{text.key}</h2>
      <div className="flex items-start gap-2 rounded-md border-[0.5px] border-border bg-background px-3 py-2 text-sm">
        <KeyRound className="mt-0.5 size-4 shrink-0 text-muted-foreground" aria-hidden />
        <span>{text.keyHint}</span>
      </div>
    </div>
  );
}
