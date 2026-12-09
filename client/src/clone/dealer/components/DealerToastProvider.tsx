import { createContext, useCallback, useContext, useRef, useState, type ReactNode } from "react";
import { CheckCircle2 } from "lucide-react";

interface ToastEntry {
  id: number;
  message: string;
}

interface DealerToastContextValue {
  showToast: (message: string) => void;
}

const DealerToastContext = createContext<DealerToastContextValue | null>(null);

/** Toast for order updates while the dealer is active (spec: durable bell/inbox + a toast for new
 * updates) — same single-slot queue+auto-dismiss pattern as admin/components/AdminToastProvider.tsx. */
export function DealerToastProvider({ children }: { children: ReactNode }) {
  const [toast, setToast] = useState<ToastEntry | null>(null);
  const idRef = useRef(0);
  const timerRef = useRef<number | undefined>(undefined);

  const showToast = useCallback((message: string) => {
    idRef.current += 1;
    setToast({ id: idRef.current, message });
    window.clearTimeout(timerRef.current);
    timerRef.current = window.setTimeout(() => setToast(null), 4000);
  }, []);

  return (
    <DealerToastContext.Provider value={{ showToast }}>
      {children}
      {toast && (
        <div role="status" className="fixed bottom-6 right-6 z-[100] flex items-center gap-2 px-4 py-3 text-[13.5px] font-semibold shadow-lift text-white bg-ink">
          <CheckCircle2 className="w-4 h-4" aria-hidden /> {toast.message}
        </div>
      )}
    </DealerToastContext.Provider>
  );
}

export function useDealerToast(): DealerToastContextValue {
  const ctx = useContext(DealerToastContext);
  if (!ctx) throw new Error("useDealerToast must be used within DealerToastProvider");
  return ctx;
}
