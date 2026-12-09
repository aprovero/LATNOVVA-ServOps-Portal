import { lazy, Suspense, useEffect, useRef, useState } from 'react';
import { ScanFace, ShieldCheck, CheckCircle2, Sun, Smartphone, UserCheck } from 'lucide-react';
import { useTranslation } from 'react-i18next';
import { Dialog, DialogContent, DialogHeader, DialogTitle, DialogDescription, DialogFooter } from '../ui/dialog';
import { Button } from '../ui/button';
import { useStore } from '../../store/useStore';
import { useAuthStore } from '../../lib/authStore';
import { supabase } from '../../lib/supabase';

const FaceCameraModal = lazy(() => import('./FaceCameraModal'));

const STAFF_ROLES = new Set(['Tech', 'Supervisor', 'Office', 'HR', 'Manager']);
const BYPASS_REENROLL_THRESHOLD = 3;
const BYPASS_LOOKBACK_DAYS = 7;

type PromptMode = 'none' | 'unenrolled' | 'forced_reenroll';
type EnrollStep = 'prompt' | 'capture' | 'verify_intro' | 'verify' | 'done';

function isValidDescriptor(raw: unknown): raw is number[] {
    return Array.isArray(raw) && raw.length === 128 && raw.every((n) => typeof n === 'number' && Number.isFinite(n));
}

function parseDescriptor(raw: unknown): number[] | null {
    if (isValidDescriptor(raw)) return raw;
    if (typeof raw === 'string') {
        try {
            const parsed = JSON.parse(raw);
            if (isValidDescriptor(parsed)) return parsed;
        } catch {}
    }
    return null;
}

function averageDescriptors(d1: number[], d2: number[]): number[] {
    if (d1.length !== 128 || d2.length !== 128) return d1;
    return d1.map((v, i) => (v + d2[i]) / 2);
}

export default function FaceIdEnrollPrompt() {
    const { i18n } = useTranslation();
    const isEs = i18n.language?.startsWith('es');

    const session = useAuthStore(s => s.session);
    const user = useAuthStore(s => s.user);
    const personnel = useStore(s => s.personnel);
    const userRole = useStore(s => s.userRole);
    const enableFacialId = useStore(s => s.platformSettings?.enableFacialId !== false);

    const [promptMode, setPromptMode] = useState<PromptMode>('none');
    const [step, setStep] = useState<EnrollStep>('prompt');
    const [targetPersonnelId, setTargetPersonnelId] = useState<string | null>(null);
    const [recentBypassCount, setRecentBypassCount] = useState<number>(0);

    const [capturedDescriptor, setCapturedDescriptor] = useState<number[] | null>(null);
    const [capturedImage, setCapturedImage] = useState<string | null>(null);
    const [isSaving, setIsSaving] = useState(false);

    const checkedBypassKeyRef = useRef<string | null>(null);

    // Derive stable primitive identity & enrollment fields so background `personnel` array refreshes
    // from initDb() do NOT cancel the in-flight attendance_events bypass check.
    const userEmail = (user?.email || '').toLowerCase();
    const resolvedId = session && user && personnel.length > 0 ? useStore.getState().resolvePersonnelId() : null;
    const currentPerson = session && user && personnel.length > 0
        ? personnel.find(
            p => p.id === resolvedId || p.id === user.id || (p.email && p.email.toLowerCase() === userEmail)
        ) ?? null
        : null;

    const personId = currentPerson?.id ?? null;
    const personFaceIdExempt = currentPerson?.subsidiaryMetadata?.faceIdExempt === true;
    const personForceReenroll = currentPerson?.subsidiaryMetadata?.forceFaceReenroll === true;
    const personFaceEnrolledAt = (currentPerson?.subsidiaryMetadata?.faceEnrolledAt as string | undefined) || null;
    const hasEnrolledFace = (() => {
        if (!currentPerson) return false;
        if (parseDescriptor(currentPerson.faceDescriptor)) return true;
        try {
            if (parseDescriptor(localStorage.getItem('cached_user_descriptor'))) return true;
        } catch {}
        return false;
    })();

    useEffect(() => {
        if (!session || !user || !enableFacialId || !personId) return;
        if (!userRole || !STAFF_ROLES.has(userRole)) return;

        // 0. Per-user Face ID exemption (never prompt or block exempt accounts)
        if (personFaceIdExempt) {
            setPromptMode('none');
            return;
        }

        // 1. Manual HR/Manager force re-enroll flag
        if (personForceReenroll) {
            setTargetPersonnelId(personId);
            setPromptMode('forced_reenroll');
            setStep('prompt');
            return;
        }

        // 2. Unenrolled user -> show once per browser session (never permanently dismissed)
        if (!hasEnrolledFace) {
            const sessionKey = `face_id_enroll_prompted_${personId}`;
            try {
                if (sessionStorage.getItem(sessionKey) === 'true') {
                    return;
                }
                sessionStorage.setItem(sessionKey, 'true');
            } catch {}
            setTargetPersonnelId(personId);
            setPromptMode('unenrolled');
            setStep('prompt');
            return;
        }

        // 3. Enrolled user -> check recent Face ID bypasses (last 7 days, strictly after last faceEnrolledAt)
        const localEnrolledAt = (() => {
            try { return localStorage.getItem(`face_enrolled_at_${personId}`); } catch { return null; }
        })();
        const effectiveEnrolledAt =
            personFaceEnrolledAt && localEnrolledAt
                ? (personFaceEnrolledAt > localEnrolledAt ? personFaceEnrolledAt : localEnrolledAt)
                : (personFaceEnrolledAt || localEnrolledAt);

        const checkKey = `${personId}|${effectiveEnrolledAt || 'none'}`;
        if (checkedBypassKeyRef.current === checkKey) return;

        if (typeof navigator !== 'undefined' && navigator.onLine === false) return;

        let cancelled = false;
        (async () => {
            try {
                const lookbackDate = new Date(Date.now() - BYPASS_LOOKBACK_DAYS * 24 * 3600 * 1000);
                const enrolledAtDate = effectiveEnrolledAt ? new Date(effectiveEnrolledAt) : null;
                const sinceDate =
                    enrolledAtDate && !Number.isNaN(enrolledAtDate.getTime()) && enrolledAtDate > lookbackDate
                        ? enrolledAtDate
                        : lookbackDate;

                const { data, error } = await (supabase.from('attendance_events') as any)
                    .select('event_id, server_received_at')
                    .eq('personnel_id', personId)
                    .eq('face_verified', false)
                    .gte('server_received_at', sinceDate.toISOString())
                    .limit(10);

                if (cancelled) return;
                if (error || !Array.isArray(data)) {
                    console.warn('[FaceIdEnrollPrompt] Bypass check warning:', error?.message);
                    return;
                }

                // Mark checked ONLY after a real, non-cancelled response
                checkedBypassKeyRef.current = checkKey;

                if (data.length >= BYPASS_REENROLL_THRESHOLD) {
                    setRecentBypassCount(data.length);
                    setTargetPersonnelId(personId);
                    setPromptMode('forced_reenroll');
                    setStep('prompt');
                }
            } catch (err) {
                console.warn('[FaceIdEnrollPrompt] Bypass check exception:', err);
            }
        })();

        return () => {
            cancelled = true;
        };
    }, [session?.user?.id, enableFacialId, personId, personFaceIdExempt, personForceReenroll, personFaceEnrolledAt, hasEnrolledFace, userRole]);

    const isForced = promptMode === 'forced_reenroll';
    const isDialogVisible = promptMode !== 'none' && (step === 'prompt' || step === 'verify_intro' || step === 'done');

    const handleSkipForNow = () => {
        if (isForced) return;
        setPromptMode('none');
    };

    const handleStartCapture = () => {
        setCapturedDescriptor(null);
        setCapturedImage(null);
        setStep('capture');
    };

    const handleCaptureSuccess = ({ image, descriptor }: { image: string; descriptor: number[] }) => {
        setCapturedImage(image);
        setCapturedDescriptor(descriptor);
        setStep('verify_intro');
    };

    const handleVerifySuccess = async ({ image, descriptor }: { image: string; descriptor: number[] }) => {
        if (!targetPersonnelId || !capturedDescriptor) {
            setStep('prompt');
            return;
        }

        setIsSaving(true);
        const finalDescriptor = averageDescriptors(capturedDescriptor, descriptor);
        const finalImage = capturedImage || image;

        const enrolledAtIso = new Date().toISOString();
        try {
            localStorage.setItem('cached_user_descriptor', JSON.stringify(finalDescriptor));
            localStorage.setItem(`face_enrolled_at_${targetPersonnelId}`, enrolledAtIso);
        } catch {}

        try {
            const currentPerson = useStore.getState().personnel.find(p => p.id === targetPersonnelId);
            const updatedMetadata = {
                ...(currentPerson?.subsidiaryMetadata || {}),
                faceEnrolledAt: enrolledAtIso,
                forceFaceReenroll: false,
            };

            await useStore.getState().updatePersonnel(targetPersonnelId, {
                image: finalImage,
                faceDescriptor: finalDescriptor,
                subsidiaryMetadata: updatedMetadata,
            });
        } catch (err) {
            console.warn('[FaceIdEnrollPrompt] Error saving verified face descriptor:', err);
        } finally {
            setIsSaving(false);
            setStep('done');
        }
    };

    const handleCameraClosedWithoutCompleting = () => {
        if (step === 'verify') {
            setStep('verify_intro');
            return;
        }
        if (isForced) {
            setStep('prompt');
        } else {
            setPromptMode('none');
        }
    };

    return (
        <>
            <Dialog
                open={isDialogVisible}
                onOpenChange={(open) => {
                    if (!open && !isForced && step !== 'done') {
                        handleSkipForNow();
                    } else if (!open && step === 'done') {
                        setPromptMode('none');
                    }
                }}
            >
                <DialogContent
                    className="sm:max-w-md rounded-3xl border border-slate-100 bg-white p-6 shadow-2xl [&>button]:hidden"
                    onPointerDownOutside={(e) => { if (isForced && step !== 'done') e.preventDefault(); }}
                    onEscapeKeyDown={(e) => { if (isForced && step !== 'done') e.preventDefault(); }}
                >
                    {step === 'prompt' && (
                        <>
                            <DialogHeader className="items-center text-center space-y-3">
                                <div className="w-14 h-14 rounded-2xl bg-teal-50 text-teal-600 flex items-center justify-center">
                                    <ScanFace size={30} />
                                </div>
                                <DialogTitle className="text-xl font-bold text-slate-900">
                                    {isForced
                                        ? (isEs ? 'Actualiza tu registro de Face ID' : 'Update Your Face ID')
                                        : (isEs ? 'Registra tu Face ID' : 'Enroll Your Face ID')}
                                </DialogTitle>
                                <DialogDescription className="text-sm text-slate-600 leading-relaxed">
                                    {isForced
                                        ? (isEs
                                            ? `Notamos que Face ID ha tenido problemas para reconocerte en tus últimos registros${recentBypassCount > 0 ? ` (${recentBypassCount} veces esta semana)` : ''}. Vamos a actualizar tu foto biométrica en unos segundos para que tus próximos marcajes funcionen sin contratiempos.`
                                            : `We noticed Face ID has had trouble recognizing you on your recent check-ins${recentBypassCount > 0 ? ` (${recentBypassCount} times this week)` : ''}. Let's quickly update your biometric photo so your next clock-ins work smoothly.`)
                                        : (isEs
                                            ? 'Aún no has completado el registro biométrico de Face ID. Es necesario para validar tu identidad al registrar entrada y salida.'
                                            : 'You have not completed Face ID biometric enrollment yet. It is required to verify your identity when clocking in and out.')}
                                </DialogDescription>
                            </DialogHeader>

                            <div className="my-2 rounded-2xl bg-slate-50 border border-slate-200/80 p-3.5 space-y-2 text-xs text-slate-700">
                                <p className="font-bold text-slate-800 text-[11px] uppercase tracking-wider">
                                    {isEs ? 'Para que funcione a la primera:' : 'Tips for a clean scan:'}
                                </p>
                                <div className="flex items-start gap-2">
                                    <Sun size={14} className="shrink-0 mt-0.5 text-amber-500" />
                                    <span>
                                        {isEs
                                            ? 'Colócate en un lugar con buena luz frontal (sin ventanas detrás de ti).'
                                            : 'Stand in good front lighting (avoid bright windows behind you).'}
                                    </span>
                                </div>
                                <div className="flex items-start gap-2">
                                    <UserCheck size={14} className="shrink-0 mt-0.5 text-teal-600" />
                                    <span>
                                        {isEs
                                            ? 'Mira de frente sin gorra, cubrebocas ni reflejos fuertes en lentes.'
                                            : 'Look straight ahead without hats, masks, or strong glare on glasses.'}
                                    </span>
                                </div>
                                <div className="flex items-start gap-2">
                                    <Smartphone size={14} className="shrink-0 mt-0.5 text-blue-600" />
                                    <span>
                                        {isEs
                                            ? 'Si tu cámara de computadora falla, haz este registro desde tu celular.'
                                            : 'If your computer webcam has issues, complete this step on your phone.'}
                                    </span>
                                </div>
                            </div>

                            <div className="rounded-xl bg-emerald-50/70 border border-emerald-100 p-3 flex items-start gap-2.5 text-xs text-emerald-900">
                                <ShieldCheck size={16} className="shrink-0 mt-0.5 text-emerald-600" />
                                <span>
                                    {isEs
                                        ? 'Haremos una captura y una prueba rápida de 2 segundos para confirmar que te reconoce al instante.'
                                        : 'We will take a photo and run a quick 2-second test to confirm it recognizes you right away.'}
                                </span>
                            </div>

                            <DialogFooter className="flex flex-col sm:flex-row gap-2 pt-2">
                                {!isForced && (
                                    <Button
                                        type="button"
                                        variant="outline"
                                        onClick={handleSkipForNow}
                                        className="w-full sm:w-auto rounded-xl"
                                    >
                                        {isEs ? 'Más tarde' : 'Later'}
                                    </Button>
                                )}
                                <Button
                                    type="button"
                                    onClick={handleStartCapture}
                                    className="w-full sm:flex-1 rounded-xl bg-teal-600 hover:bg-teal-700 text-white font-semibold"
                                >
                                    {isForced
                                        ? (isEs ? 'Actualizar Face ID ahora' : 'Update Face ID Now')
                                        : (isEs ? 'Registrar Face ID ahora' : 'Enroll Face ID Now')}
                                </Button>
                            </DialogFooter>
                        </>
                    )}

                    {step === 'verify_intro' && (
                        <>
                            <DialogHeader className="items-center text-center space-y-3">
                                <div className="w-14 h-14 rounded-2xl bg-emerald-50 text-emerald-600 flex items-center justify-center">
                                    <CheckCircle2 size={30} />
                                </div>
                                <DialogTitle className="text-xl font-bold text-slate-900">
                                    {isEs ? '¡Foto capturada! Paso 2 de 2' : 'Photo Captured! Step 2 of 2'}
                                </DialogTitle>
                                <DialogDescription className="text-sm text-slate-600 leading-relaxed">
                                    {isEs
                                        ? 'Ahora hagamos una verificación rápida para confirmar que tu nueva foto te reconoce correctamente antes de guardarla.'
                                        : "Now let's run a quick verification check to confirm your new photo recognizes you accurately before saving."}
                                </DialogDescription>
                            </DialogHeader>

                            <DialogFooter className="flex flex-col sm:flex-row gap-2 pt-3">
                                <Button
                                    type="button"
                                    variant="outline"
                                    onClick={handleStartCapture}
                                    className="w-full sm:w-auto rounded-xl"
                                >
                                    {isEs ? 'Tomar otra foto' : 'Retake Photo'}
                                </Button>
                                <Button
                                    type="button"
                                    onClick={() => setStep('verify')}
                                    className="w-full sm:flex-1 rounded-xl bg-teal-600 hover:bg-teal-700 text-white font-semibold"
                                >
                                    {isEs ? 'Probar verificación ahora' : 'Run Verification Test'}
                                </Button>
                            </DialogFooter>
                        </>
                    )}

                    {step === 'done' && (
                        <>
                            <DialogHeader className="items-center text-center space-y-3">
                                <div className="w-14 h-14 rounded-2xl bg-emerald-50 text-emerald-600 flex items-center justify-center">
                                    <CheckCircle2 size={32} />
                                </div>
                                <DialogTitle className="text-xl font-bold text-slate-900">
                                    {isEs ? '¡Face ID listo y verificado!' : 'Face ID Ready & Verified!'}
                                </DialogTitle>
                                <DialogDescription className="text-sm text-slate-600 leading-relaxed">
                                    {isEs
                                        ? 'Tu nuevo registro biométrico pasó la prueba de verificación y quedó guardado. Tus próximos registros serán rápidos y sin errores.'
                                        : 'Your new biometric profile passed the verification test and has been saved. Your next clock-ins should work smoothly.'}
                                </DialogDescription>
                            </DialogHeader>

                            <DialogFooter className="pt-3">
                                <Button
                                    type="button"
                                    disabled={isSaving}
                                    onClick={() => setPromptMode('none')}
                                    className="w-full rounded-xl bg-teal-600 hover:bg-teal-700 text-white font-semibold"
                                >
                                    {isEs ? 'Continuar al portal' : 'Continue to Portal'}
                                </Button>
                            </DialogFooter>
                        </>
                    )}
                </DialogContent>
            </Dialog>

            {(step === 'capture' || step === 'verify') && (
                <Suspense fallback={null}>
                    <FaceCameraModal
                        isOpen={true}
                        onClose={handleCameraClosedWithoutCompleting}
                        mode={step === 'capture' ? 'enroll' : 'verify'}
                        referenceDescriptor={step === 'verify' ? (capturedDescriptor || undefined) : undefined}
                        allowBypass={false}
                        onSuccess={step === 'capture' ? handleCaptureSuccess : handleVerifySuccess}
                    />
                </Suspense>
            )}
        </>
    );
}
