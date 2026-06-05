-- ============================================================================
-- Bounded AI Coach — audit, policy, and instance tables
-- Spec: amakaflow-docs/specs/2026-06-04-bounded-ai-coach.md
-- ADR: amakaflow-docs/decisions/ADR-010-bounded-coach-chat-api-orchestrator.md
-- ============================================================================

-- ============================================================================
-- coach_instances — logical coach per subscriber
-- ============================================================================
CREATE TABLE IF NOT EXISTS coach_instances (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    user_id TEXT NOT NULL REFERENCES profiles(id) ON DELETE CASCADE,
    tier TEXT NOT NULL DEFAULT 'standard' CHECK (tier IN ('standard', 'pro', 'premium')),
    model_profile JSONB NOT NULL DEFAULT '{}',
    feature_flags JSONB NOT NULL DEFAULT '{}',
    is_active BOOLEAN NOT NULL DEFAULT TRUE,
    created_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    updated_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    UNIQUE (user_id)
);

CREATE INDEX IF NOT EXISTS idx_coach_instances_user_id ON coach_instances(user_id);

-- ============================================================================
-- coach_runs — every decide/execute cycle
-- ============================================================================
CREATE TABLE IF NOT EXISTS coach_runs (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    user_id TEXT NOT NULL REFERENCES profiles(id) ON DELETE CASCADE,
    coach_instance_id UUID REFERENCES coach_instances(id) ON DELETE SET NULL,
    run_type TEXT NOT NULL CHECK (run_type IN ('decide', 'execute', 'adapt_week', 'snapshot')),
    status TEXT NOT NULL DEFAULT 'started' CHECK (status IN (
        'started', 'completed', 'failed', 'policy_rejected', 'dry_run'
    )),
    snapshot_version TEXT,
    prompt_hash TEXT,
    model TEXT,
    input_tokens INTEGER,
    output_tokens INTEGER,
    latency_ms INTEGER,
    outcome JSONB NOT NULL DEFAULT '{}',
    error_message TEXT,
    created_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    completed_at TIMESTAMPTZ
);

CREATE INDEX IF NOT EXISTS idx_coach_runs_user_created ON coach_runs(user_id, created_at DESC);
CREATE INDEX IF NOT EXISTS idx_coach_runs_instance ON coach_runs(coach_instance_id) WHERE coach_instance_id IS NOT NULL;

-- ============================================================================
-- coach_decisions — immutable decision records
-- ============================================================================
CREATE TABLE IF NOT EXISTS coach_decisions (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    user_id TEXT NOT NULL REFERENCES profiles(id) ON DELETE CASCADE,
    coach_run_id UUID NOT NULL REFERENCES coach_runs(id) ON DELETE CASCADE,
    decision_kind TEXT NOT NULL CHECK (decision_kind IN ('no_change', 'ask_user', 'tool_call')),
    rationale TEXT NOT NULL DEFAULT '',
    tool_name TEXT,
    tool_input JSONB,
    policy_result JSONB NOT NULL DEFAULT '{}',
    requires_confirmation BOOLEAN NOT NULL DEFAULT FALSE,
    executed_at TIMESTAMPTZ,
    execution_log_id UUID,
    created_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE INDEX IF NOT EXISTS idx_coach_decisions_user_created ON coach_decisions(user_id, created_at DESC);
CREATE INDEX IF NOT EXISTS idx_coach_decisions_run ON coach_decisions(coach_run_id);

-- ============================================================================
-- coach_policies — per-user policy overrides
-- ============================================================================
CREATE TABLE IF NOT EXISTS coach_policies (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    user_id TEXT NOT NULL REFERENCES profiles(id) ON DELETE CASCADE,
    policy_key TEXT NOT NULL,
    value JSONB NOT NULL DEFAULT '{}',
    created_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    updated_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    UNIQUE (user_id, policy_key)
);

CREATE INDEX IF NOT EXISTS idx_coach_policies_user ON coach_policies(user_id);

-- ============================================================================
-- coach_tool_grants — auto vs confirm per tool
-- ============================================================================
CREATE TABLE IF NOT EXISTS coach_tool_grants (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    user_id TEXT NOT NULL REFERENCES profiles(id) ON DELETE CASCADE,
    tool_name TEXT NOT NULL,
    grant_mode TEXT NOT NULL DEFAULT 'confirm' CHECK (grant_mode IN ('auto', 'confirm', 'block')),
    risk_tier TEXT NOT NULL DEFAULT 'medium' CHECK (risk_tier IN ('read', 'low', 'medium', 'high')),
    created_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    updated_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    UNIQUE (user_id, tool_name)
);

CREATE INDEX IF NOT EXISTS idx_coach_tool_grants_user ON coach_tool_grants(user_id);

-- ============================================================================
-- plan_revisions — optional aggregate calendar diff (or derive from pending_actions)
-- ============================================================================
CREATE TABLE IF NOT EXISTS plan_revisions (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    user_id TEXT NOT NULL REFERENCES profiles(id) ON DELETE CASCADE,
    coach_decision_id UUID REFERENCES coach_decisions(id) ON DELETE SET NULL,
    week_start DATE NOT NULL,
    state_diff JSONB NOT NULL DEFAULT '{}',
    pending_action_ids UUID[] NOT NULL DEFAULT '{}',
    created_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE INDEX IF NOT EXISTS idx_plan_revisions_user_week ON plan_revisions(user_id, week_start DESC);

-- ============================================================================
-- updated_at triggers
-- ============================================================================
CREATE OR REPLACE FUNCTION update_bounded_coach_updated_at()
RETURNS TRIGGER AS $$
BEGIN
    NEW.updated_at = NOW();
    RETURN NEW;
END;
$$ LANGUAGE plpgsql;

CREATE TRIGGER trg_coach_instances_updated_at
    BEFORE UPDATE ON coach_instances
    FOR EACH ROW
    EXECUTE FUNCTION update_bounded_coach_updated_at();

CREATE TRIGGER trg_coach_policies_updated_at
    BEFORE UPDATE ON coach_policies
    FOR EACH ROW
    EXECUTE FUNCTION update_bounded_coach_updated_at();

CREATE TRIGGER trg_coach_tool_grants_updated_at
    BEFORE UPDATE ON coach_tool_grants
    FOR EACH ROW
    EXECUTE FUNCTION update_bounded_coach_updated_at();

-- ============================================================================
-- RLS
-- ============================================================================
ALTER TABLE coach_instances ENABLE ROW LEVEL SECURITY;
ALTER TABLE coach_runs ENABLE ROW LEVEL SECURITY;
ALTER TABLE coach_decisions ENABLE ROW LEVEL SECURITY;
ALTER TABLE coach_policies ENABLE ROW LEVEL SECURITY;
ALTER TABLE coach_tool_grants ENABLE ROW LEVEL SECURITY;
ALTER TABLE plan_revisions ENABLE ROW LEVEL SECURITY;

-- User policies (auth.uid pattern — matches coach_memories / pending_actions in backend db)
CREATE POLICY coach_instances_user_policy ON coach_instances
    FOR ALL
    USING (user_id = auth.uid()::text)
    WITH CHECK (user_id = auth.uid()::text);

CREATE POLICY coach_runs_user_select ON coach_runs
    FOR SELECT
    USING (user_id = auth.uid()::text);

CREATE POLICY coach_decisions_user_select ON coach_decisions
    FOR SELECT
    USING (user_id = auth.uid()::text);

CREATE POLICY coach_policies_user_policy ON coach_policies
    FOR ALL
    USING (user_id = auth.uid()::text)
    WITH CHECK (user_id = auth.uid()::text);

CREATE POLICY coach_tool_grants_user_policy ON coach_tool_grants
    FOR ALL
    USING (user_id = auth.uid()::text)
    WITH CHECK (user_id = auth.uid()::text);

CREATE POLICY plan_revisions_user_select ON plan_revisions
    FOR SELECT
    USING (user_id = auth.uid()::text);

-- Service role: backend chat-api inserts runs/decisions; users read via app
CREATE POLICY coach_runs_service_insert ON coach_runs
    FOR INSERT
    WITH CHECK (true);

CREATE POLICY coach_decisions_service_insert ON coach_decisions
    FOR INSERT
    WITH CHECK (true);

CREATE POLICY plan_revisions_service_insert ON plan_revisions
    FOR INSERT
    WITH CHECK (true);

CREATE POLICY coach_instances_service_all ON coach_instances
    FOR ALL
    USING (true)
    WITH CHECK (true);

CREATE POLICY coach_runs_service_all ON coach_runs
    FOR ALL
    USING (true)
    WITH CHECK (true);

CREATE POLICY coach_decisions_service_all ON coach_decisions
    FOR ALL
    USING (true)
    WITH CHECK (true);

CREATE POLICY coach_policies_service_all ON coach_policies
    FOR ALL
    USING (true)
    WITH CHECK (true);

CREATE POLICY coach_tool_grants_service_all ON coach_tool_grants
    FOR ALL
    USING (true)
    WITH CHECK (true);

CREATE POLICY plan_revisions_service_all ON plan_revisions
    FOR ALL
    USING (true)
    WITH CHECK (true);

-- ============================================================================
-- Extend pending_actions.agent when table exists (bounded_coach writes)
-- ============================================================================
DO $$
BEGIN
    IF EXISTS (
        SELECT 1 FROM information_schema.tables
        WHERE table_schema = 'public' AND table_name = 'pending_actions'
    ) THEN
        ALTER TABLE pending_actions DROP CONSTRAINT IF EXISTS pending_actions_agent_check;
        ALTER TABLE pending_actions ADD CONSTRAINT pending_actions_agent_check
            CHECK (agent IN (
                'scheduler', 'stryd_sync', 'strava_enricher', 'garmin_pusher', 'bounded_coach'
            ));
    END IF;
END $$;
