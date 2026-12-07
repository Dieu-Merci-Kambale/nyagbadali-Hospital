-- =========================================================================
-- NYAGBADALI — FACTURATION DU SÉJOUR PAR LE MÉDECIN CHEF (07/12/2026)
-- -------------------------------------------------------------------------
-- À exécuter dans l'éditeur SQL de Supabase, APRÈS 20261025_tarifs_consultation_suppression.sql
-- (et 20261021_assurances.sql).
--
-- Le médecin chef peut facturer les journées d'hospitalisation d'un séjour,
-- sans accéder au module Facturation :
--   * seules les journées non encore facturées sont facturées (même calcul que
--     elements_a_facturer : un jour entamé compte pour un jour) ;
--   * au tarif du catalogue (HOSP-STD, ou HOSP-SI pour un lit de soins
--     intensifs), sans possibilité de modifier le prix ;
--   * la part assurance est celle de l'assureur enregistré du patient
--     (actif, contrat en cours, plafond par facture respecté) ;
--   * la facture est créée « en attente » : le paiement reste à la caisse.
-- Le médecin chef ne reçoit AUCUN droit d'écriture direct sur les tables
-- factures et lignes_facture : il passe uniquement par facturer_sejour().
-- Super administrateur, administrateur et caissier peuvent aussi l'utiliser.
-- Idempotent : peut être relancé sans risque, ne modifie aucune donnée.
-- =========================================================================

-- -------------------------------------------------------------------------
-- 1. APERÇU : ce que la facture du séjour contiendrait maintenant
-- -------------------------------------------------------------------------
DROP FUNCTION IF EXISTS public.sejour_a_facturer(UUID);

CREATE OR REPLACE FUNCTION public.sejour_a_facturer(p_hospitalisation_id UUID)
RETURNS TABLE (
  patient_id UUID,
  patient_nom TEXT,
  patient_code TEXT,
  date_admission TIMESTAMPTZ,
  date_sortie TIMESTAMPTZ,
  jours_sejour INTEGER,
  jours_factures INTEGER,
  quantite INTEGER,
  code_acte TEXT,
  description TEXT,
  prix_unitaire NUMERIC,
  montant_total NUMERIC,
  assureur_id UUID,
  assureur_nom TEXT,
  taux_assurance NUMERIC,
  montant_assurance NUMERIC,
  montant_patient NUMERIC,
  remarque_assurance TEXT
)
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  h RECORD;
  v_jours INTEGER;
  v_deja INTEGER;
  v_qte INTEGER;
  v_code TEXT;
  v_lib TEXT;
  v_det TEXT;
  v_prix NUMERIC;
  v_total NUMERIC;
  v_ass assureurs%ROWTYPE;
  v_taux NUMERIC := 0;
  v_part NUMERIC := 0;
  v_remarque TEXT := NULL;
BEGIN
  IF NOT public.has_role(ARRAY['super_admin', 'admin', 'caissier', 'medecin_chef']) THEN
    RAISE EXCEPTION 'Facturation du séjour réservée au médecin chef et à la caisse.';
  END IF;

  SELECT ho.id, ho.patient_id, ho.date_admission, ho.date_sortie, l.type_lit,
         pa.prenom, pa.nom, pa.code_patient, pa.assureur_id
    INTO h
  FROM hospitalisations ho
  JOIN patients pa ON pa.id = ho.patient_id
  LEFT JOIN lits l ON l.id = ho.lit_id
  WHERE ho.id = p_hospitalisation_id;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Séjour introuvable.';
  END IF;

  -- Journées du séjour (jour entamé = jour dû), comme elements_a_facturer()
  v_jours := GREATEST(1, CEIL(EXTRACT(EPOCH FROM (COALESCE(h.date_sortie, NOW()) - h.date_admission)) / 86400.0))::INTEGER;

  -- Journées déjà portées sur une facture non annulée (lignes reliées au séjour,
  -- ou anciennes lignes HOSP* d'une facture rattachée au séjour)
  SELECT COALESCE(sum(lf.quantite), 0)::INTEGER INTO v_deja
  FROM lignes_facture lf
  JOIN factures f ON f.id = lf.facture_id
  WHERE f.statut <> 'annulée'
    AND (
      (lf.source_type = 'hospitalisation' AND lf.source_id = h.id)
      OR (lf.source_type IS NULL AND f.hospitalisation_id = h.id AND lf.code_acte LIKE 'HOSP%')
    );

  v_qte := GREATEST(0, v_jours - v_deja);
  v_code := CASE WHEN h.type_lit = 'soins_intensifs' THEN 'HOSP-SI' ELSE 'HOSP-STD' END;
  v_lib := CASE WHEN h.type_lit = 'soins_intensifs' THEN 'Journées de soins intensifs' ELSE 'Journées d''hospitalisation' END;
  v_det := 'Séjour du ' || to_char(h.date_admission AT TIME ZONE 'Africa/Lubumbashi', 'DD/MM/YYYY')
    || CASE WHEN h.date_sortie IS NULL THEN ' (en cours)' ELSE ' au ' || to_char(h.date_sortie AT TIME ZONE 'Africa/Lubumbashi', 'DD/MM/YYYY') END
    || CASE WHEN v_deja > 0 THEN ' — ' || v_deja || ' j déjà facturé(s)' ELSE '' END;

  -- Tarif du catalogue (actif) : jamais saisi par l'utilisateur
  SELECT a.prix INTO v_prix FROM actes_tarifs a WHERE a.code = v_code AND a.actif;
  v_total := COALESCE(v_prix, 0) * v_qte;

  -- Part assurance : assureur enregistré, actif, contrat en cours, plafond par facture
  IF h.assureur_id IS NOT NULL THEN
    SELECT * INTO v_ass FROM assureurs WHERE id = h.assureur_id;
    IF NOT v_ass.actif THEN
      v_remarque := 'Assureur désactivé : aucune prise en charge.';
    ELSIF v_ass.date_fin_contrat IS NOT NULL AND v_ass.date_fin_contrat < (NOW() AT TIME ZONE 'Africa/Lubumbashi')::DATE THEN
      v_remarque := 'Contrat de l''assureur échu : aucune prise en charge.';
    ELSE
      v_taux := LEAST(100, GREATEST(0, COALESCE(v_ass.taux_couverture, 0)));
      v_part := ROUND(v_total * v_taux / 100);
      IF v_ass.plafond_facture IS NOT NULL AND v_ass.plafond_facture > 0 AND v_part > v_ass.plafond_facture THEN
        v_part := ROUND(v_ass.plafond_facture);
        v_remarque := 'Part assurance limitée au plafond par facture.';
      END IF;
    END IF;
  END IF;

  RETURN QUERY SELECT
    h.patient_id,
    (h.prenom || ' ' || h.nom)::TEXT,
    h.code_patient::TEXT,
    h.date_admission,
    h.date_sortie,
    v_jours,
    v_deja,
    v_qte,
    v_code,
    (v_lib || ' — ' || v_det)::TEXT,
    v_prix,
    v_total,
    CASE WHEN v_taux > 0 THEN v_ass.id ELSE NULL END,
    v_ass.nom::TEXT,
    v_taux,
    v_part,
    v_total - v_part,
    v_remarque;
END;
$$;

REVOKE ALL ON FUNCTION public.sejour_a_facturer(UUID) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.sejour_a_facturer(UUID) TO authenticated;

-- -------------------------------------------------------------------------
-- 2. FACTURATION : crée la facture des journées restant dues
-- -------------------------------------------------------------------------
-- p_montant_attendu : total affiché à l'utilisateur. Si une journée s'est
-- ajoutée (ou a été facturée ailleurs) entre l'aperçu et la confirmation, la
-- facturation est refusée pour qu'il revoie le montant.
DROP FUNCTION IF EXISTS public.facturer_sejour(UUID, NUMERIC);

CREATE OR REPLACE FUNCTION public.facturer_sejour(p_hospitalisation_id UUID, p_montant_attendu NUMERIC DEFAULT NULL)
RETURNS TABLE (
  facture_id UUID,
  numero_facture TEXT,
  montant_total NUMERIC,
  montant_patient NUMERIC
)
LANGUAGE plpgsql
VOLATILE
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  s RECORD;
  v_numero TEXT;
  v_facture_id UUID;
  v_essai INTEGER := 0;
BEGIN
  IF NOT public.has_role(ARRAY['super_admin', 'admin', 'caissier', 'medecin_chef']) THEN
    RAISE EXCEPTION 'Facturation du séjour réservée au médecin chef et à la caisse.';
  END IF;

  -- Verrou sur le séjour : deux facturations simultanées ne peuvent pas
  -- facturer deux fois les mêmes journées
  PERFORM 1 FROM hospitalisations WHERE id = p_hospitalisation_id FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Séjour introuvable.';
  END IF;

  SELECT * INTO s FROM public.sejour_a_facturer(p_hospitalisation_id);

  IF s.quantite <= 0 THEN
    RAISE EXCEPTION 'Toutes les journées de ce séjour sont déjà facturées.';
  END IF;
  IF COALESCE(s.prix_unitaire, 0) <= 0 THEN
    RAISE EXCEPTION 'Le tarif « % » n''est pas fixé dans le catalogue des actes : demandez à l''administration de le renseigner.', s.code_acte;
  END IF;
  IF p_montant_attendu IS NOT NULL AND p_montant_attendu <> s.montant_total THEN
    RAISE EXCEPTION 'Le montant du séjour a changé (% FC au lieu de % FC) : vérifiez de nouveau avant de facturer.', s.montant_total, p_montant_attendu;
  END IF;

  -- Numéro au format de l'application : FAC-AAAAMMJJ-NNNN
  LOOP
    v_essai := v_essai + 1;
    v_numero := 'FAC-' || to_char(NOW() AT TIME ZONE 'Africa/Lubumbashi', 'YYYYMMDD') || '-'
      || lpad(floor(random() * 10000)::INTEGER::TEXT, 4, '0');
    EXIT WHEN NOT EXISTS (SELECT 1 FROM factures f WHERE f.numero_facture = v_numero);
    IF v_essai >= 20 THEN
      RAISE EXCEPTION 'Impossible d''attribuer un numéro de facture : réessayez.';
    END IF;
  END LOOP;

  INSERT INTO factures (
    numero_facture, patient_id, consultation_id, hospitalisation_id,
    montant_total, montant_assurance, montant_patient, tva, statut, date_facture, assureur_id
  ) VALUES (
    v_numero, s.patient_id, NULL, p_hospitalisation_id,
    s.montant_total, s.montant_assurance, s.montant_patient, 0,
    CASE WHEN s.montant_patient = 0 THEN 'payée' ELSE 'en_attente' END,
    NOW(), s.assureur_id
  )
  RETURNING id INTO v_facture_id;

  INSERT INTO lignes_facture (
    facture_id, description, code_acte, quantite, prix_unitaire, montant,
    couvert_assurance, source_type, source_id
  ) VALUES (
    v_facture_id, s.description, s.code_acte, s.quantite, s.prix_unitaire, s.montant_total,
    s.taux_assurance > 0, 'hospitalisation', p_hospitalisation_id
  );

  RETURN QUERY SELECT v_facture_id, v_numero, s.montant_total, s.montant_patient;
END;
$$;

REVOKE ALL ON FUNCTION public.facturer_sejour(UUID, NUMERIC) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.facturer_sejour(UUID, NUMERIC) TO authenticated;

NOTIFY pgrst, 'reload schema';
