'use client';

import { useEffect, useState } from 'react';
import { AlertCircle, CheckCircle2, Loader2, Receipt, Shield } from 'lucide-react';
import { toast } from 'react-hot-toast';
import { supabase } from '@/lib/supabase';
import Modal from '@/components/ui/Modal';
import { explainDbError, formatMoney } from '@/lib/format';

/** Ligne renvoyée par la fonction sejour_a_facturer de la base. */
type ApercuSejour = {
  jours_sejour: number;
  jours_factures: number;
  quantite: number;
  code_acte: string;
  description: string;
  prix_unitaire: number | null;
  montant_total: number;
  assureur_nom: string | null;
  taux_assurance: number;
  montant_assurance: number;
  montant_patient: number;
  remarque_assurance: string | null;
};

type Props = {
  hospitalisationId: string;
  onClose: () => void;
  onFacture?: () => void;
};

/**
 * Facturation des journées d'un séjour sans passer par le module Facturation
 * (médecin chef) : tarif du catalogue, part assurance calculée par la base,
 * aucune modification possible. Le paiement se fait ensuite à la caisse.
 * À monter seulement quand la fenêtre est ouverte : l'aperçu est rechargé à chaque ouverture.
 */
export default function FacturerSejourModal({ hospitalisationId, onClose, onFacture }: Props) {
  const [apercu, setApercu] = useState<ApercuSejour | null>(null);
  const [loading, setLoading] = useState(true);
  const [error, setError] = useState('');
  const [saving, setSaving] = useState(false);

  useEffect(() => {
    let ignore = false;
    supabase.rpc('sejour_a_facturer', { p_hospitalisation_id: hospitalisationId }).then(({ data, error: err }) => {
      if (ignore) return;
      setLoading(false);
      if (err) {
        setError(explainDbError(err));
        return;
      }
      const row = (Array.isArray(data) ? data[0] : data) as ApercuSejour | undefined;
      if (!row) {
        setError('Séjour introuvable.');
        return;
      }
      setApercu(row);
    });
    return () => { ignore = true; };
  }, [hospitalisationId]);

  const sansTarif = !!apercu && Number(apercu.prix_unitaire || 0) <= 0;
  const rienAFacturer = !!apercu && apercu.quantite <= 0;
  const facturable = !!apercu && !sansTarif && !rienAFacturer;

  const handleFacturer = async () => {
    if (!apercu || !facturable) return;
    setSaving(true);
    const { data, error: err } = await supabase.rpc('facturer_sejour', {
      p_hospitalisation_id: hospitalisationId,
      p_montant_attendu: apercu.montant_total,
    });
    setSaving(false);
    if (err) {
      toast.error(explainDbError(err));
      return;
    }
    const facture = (Array.isArray(data) ? data[0] : data) as { numero_facture: string; montant_patient: number } | undefined;
    toast.success(
      Number(facture?.montant_patient || 0) > 0
        ? `Facture ${facture?.numero_facture} créée : ${formatMoney(facture?.montant_patient)} à encaisser à la caisse.`
        : `Facture ${facture?.numero_facture} créée : prise en charge totale par l'assurance.`,
      { duration: 6000 },
    );
    onFacture?.();
    onClose();
  };

  return (
    <Modal
      open
      title="Facturer le séjour"
      onClose={onClose}
      footer={(
        <>
          <button className="btn btn-outline" onClick={onClose}>Annuler</button>
          <button className="btn btn-primary" onClick={handleFacturer} disabled={!facturable || saving}>
            {saving ? <Loader2 size={16} className="animate-spin" /> : <Receipt size={16} />} Confirmer la facturation
          </button>
        </>
      )}
    >
      {loading ? (
        <div style={{ display: 'flex', justifyContent: 'center', padding: 30 }}><Loader2 size={20} className="animate-spin" /></div>
      ) : error ? (
        <div className="alert alert-danger"><AlertCircle size={18} /> {error}</div>
      ) : apercu ? (
        <div style={{ display: 'flex', flexDirection: 'column', gap: 16 }}>
          <div style={{ fontSize: 14, color: 'var(--neutral-600)' }}>
            Durée du séjour : <strong>{apercu.jours_sejour} j</strong>
            {apercu.jours_factures > 0 && <> • déjà facturé(s) : <strong>{apercu.jours_factures} j</strong></>}
          </div>

          {rienAFacturer ? (
            <div className="alert alert-success"><CheckCircle2 size={18} /> Toutes les journées de ce séjour sont déjà facturées.</div>
          ) : (
            <>
              <table className="data-table">
                <thead>
                  <tr>
                    <th>Prestation</th>
                    <th style={{ textAlign: 'right' }}>Jours</th>
                    <th style={{ textAlign: 'right' }}>Prix / jour</th>
                    <th style={{ textAlign: 'right' }}>Montant</th>
                  </tr>
                </thead>
                <tbody>
                  <tr>
                    <td>
                      {apercu.description}
                      <div style={{ fontSize: 12, color: 'var(--neutral-500)' }}>{apercu.code_acte}</div>
                    </td>
                    <td style={{ textAlign: 'right' }}>{apercu.quantite}</td>
                    <td style={{ textAlign: 'right' }}>{sansTarif ? '—' : formatMoney(apercu.prix_unitaire)}</td>
                    <td style={{ textAlign: 'right', fontWeight: 600 }}>{sansTarif ? '—' : formatMoney(apercu.montant_total)}</td>
                  </tr>
                </tbody>
              </table>

              {sansTarif ? (
                <div className="alert alert-warning">
                  <AlertCircle size={18} /> Le tarif « {apercu.code_acte} » n&apos;est pas fixé dans le catalogue des actes : demandez à l&apos;administration de le renseigner avant de facturer.
                </div>
              ) : (
                <div style={{ display: 'flex', flexDirection: 'column', gap: 6, fontSize: 14, marginLeft: 'auto', minWidth: 260 }}>
                  <div style={{ display: 'flex', justifyContent: 'space-between' }}>
                    <span>Total</span><strong>{formatMoney(apercu.montant_total)}</strong>
                  </div>
                  {Number(apercu.montant_assurance) > 0 && (
                    <div style={{ display: 'flex', justifyContent: 'space-between' }}>
                      <span>Part assurance ({Number(apercu.taux_assurance)} %)</span><span>- {formatMoney(apercu.montant_assurance)}</span>
                    </div>
                  )}
                  <div style={{ display: 'flex', justifyContent: 'space-between', fontSize: 16, borderTop: '1px solid var(--neutral-200)', paddingTop: 6 }}>
                    <span>Net à payer par le patient</span><strong>{formatMoney(apercu.montant_patient)}</strong>
                  </div>
                </div>
              )}

              {apercu.assureur_nom && (
                <p style={{ display: 'flex', alignItems: 'center', gap: 6, fontSize: 13, color: apercu.remarque_assurance ? 'var(--warning-600, #b45309)' : 'var(--primary-700)', fontWeight: 600, margin: 0 }}>
                  <Shield size={14} /> {apercu.assureur_nom}{apercu.remarque_assurance ? ` — ${apercu.remarque_assurance}` : ` — couverture ${Number(apercu.taux_assurance)} %`}
                </p>
              )}

              <p className="form-help" style={{ margin: 0 }}>
                Tarif du catalogue, non modifiable. La facture sera transmise à la caisse, qui encaissera le paiement.
              </p>
            </>
          )}
        </div>
      ) : null}
    </Modal>
  );
}
