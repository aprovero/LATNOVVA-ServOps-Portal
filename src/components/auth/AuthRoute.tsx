import React from 'react';
import { Outlet } from 'react-router-dom';
import { useAuthStore } from '../../lib/authStore';
import { isPersonnelInactive, isStaffRole } from '../../lib/roleAuth';

export const AuthRoute: React.FC = () => {
    // ─── AUTH HARDENING ────────────────────────────────────────────────────────
    // We use narrow selectors to avoid infinite render loops.
    const session = useAuthStore(state => state.session);
    const loading = useAuthStore(state => state.loading);
    const identity = useAuthStore(state => state.identity);
    const personnel = useAuthStore(state => state.profile);
    const signOut = useAuthStore(state => state.signOut);

    React.useEffect(() => {
        // Hardened Auth Guard: Imperative redirect if initialized but no session
        if (!loading && !session) {
            if (window.location.pathname !== '/login') {
                window.location.href = '/login';
            }
        }
    }, [loading, session]);

    if (loading) {
        return (
            <div className="min-h-[100dvh] flex items-center justify-center bg-[#F8FAFC]">
                <div className="flex flex-col items-center gap-4">
                    <img src="/APROVERO_LOGO.png" alt="Aprovero Loading" className="h-8 animate-pulse opacity-50" />
                    <div className="w-6 h-6 border-2 border-[#0097A7] border-t-transparent rounded-full animate-spin"></div>
                </div>
            </div>
        );
    }

    if (!session) {
        return null; // The useEffect will handle the redirect imperatively to completely wipe memory state
    }

    // V6-PEND-032: Fail-closed five-role internal portal gate.
    // Retired Customer accounts, unknown roles, malformed roles, or missing authoritative profiles
    // are denied protected application entry without redirect loops or fallback to any internal role.
    if (!isStaffRole(identity?.role)) {
        return (
            <div className="min-h-[100dvh] flex items-center justify-center bg-slate-950 text-slate-100 p-6">
                <div className="max-w-md w-full bg-slate-900 border border-red-500/40 rounded-2xl p-6 shadow-2xl space-y-4">
                    <div className="text-red-400 text-xs font-bold uppercase tracking-wider">
                        Internal Portal Only — Access Restricted
                    </div>
                    <h1 className="text-xl font-bold text-white">
                        This account is not authorized for internal portal access
                    </h1>
                    <p className="text-sm text-slate-300 leading-relaxed">
                        LATNOVVA ServiceTool is restricted exclusively to authorized internal personnel
                        (Manager, HR, Supervisor, Office, Tech). External Customer portal access has
                        been permanently retired. Please sign out or contact your LATNOVVA administrator.
                    </p>
                    <div className="pt-2">
                        <button
                            type="button"
                            onClick={() => signOut()}
                            className="w-full py-2.5 px-4 rounded-xl bg-red-500 hover:bg-red-400 text-white font-semibold text-sm transition-colors"
                        >
                            Sign Out
                        </button>
                    </div>
                </div>
            </div>
        );
    }

    // V6-PEND-029: Deny protected application entry for inactive personnel without
    // creating a login loop or deleting any preserved unsynchronized Attendance evidence.
    if (isPersonnelInactive(identity?.role, personnel)) {
        return (
            <div className="min-h-[100dvh] flex items-center justify-center bg-slate-950 text-slate-100 p-6">
                <div className="max-w-md w-full bg-slate-900 border border-amber-500/40 rounded-2xl p-6 shadow-2xl space-y-4">
                    <div className="text-amber-400 text-xs font-bold uppercase tracking-wider">
                        Account Inactive — Access Restricted
                    </div>
                    <h1 className="text-xl font-bold text-white">
                        Your personnel account is currently inactive
                    </h1>
                    <p className="text-sm text-slate-300 leading-relaxed">
                        Access to operational modules and new Attendance activity has been disabled
                        for this account. Any locally cached Attendance evidence on this device has
                        been preserved for review. Please contact HR or your Manager if you believe
                        this is an error.
                    </p>
                    <div className="pt-2">
                        <button
                            type="button"
                            onClick={() => signOut()}
                            className="w-full py-2.5 px-4 rounded-xl bg-amber-500 hover:bg-amber-400 text-slate-950 font-semibold text-sm transition-colors"
                        >
                            Sign Out
                        </button>
                    </div>
                </div>
            </div>
        );
    }

    // Pass the wall smoothly. Logic for identity is now strictly handled by
    // the Supabase session and personnel profile in background, with NO 
    // reactive persona switching loops.
    return <Outlet />;
};
