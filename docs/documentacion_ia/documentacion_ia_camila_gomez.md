# Declaración de uso de IA - Camila Gómez / frontend
## E1
> - **Modelo:** 3.8 Flash

> - **Plataforma:** Gemini
> - **Cómo se usó:** Se uso en todos los archivos `.css`, para configurar el token, configuración de Auth0Provider y correción de ciclos en curso y de proposals.

> - **Archivos/partes afectadas:** 
>   - `src/services/httpClient.ts`
>   - `src/services/apiService.ts`
>   - `src/types/api.ts`
>   - `src/App.tsx`
>   - `src/components/AxiosAuthBridge.tsx`
>   - `src/components/ProtectedRoute.tsx`
>   - `src/components/CyclesErrorBoundary.tsx`
>   - `src/pages/Proposals/ProposalsPage.tsx`
>   - `src/pages/Cycles/CyclesPage.tsx`

## E2
> - **Modelo:** 3.8 Flash

> - **Plataforma:** Gemini
> - **Cómo se usó:** Se uso en los nuevos archivos `.css`, para configurar nueva logica de ciclos y market live.

> - **Archivos/partes afectadas:** 
>   - `frontend/src/services/apiService.ts`
>   - `frontend/src/types/api.ts`
>   - `frontend/src/pages/Cycles/CyclesPage.tsx`
>   - `frontend/src/pages/MarketAdmin/MarketAdminPage.tsx`
>   - `frontend/src/pages/SpanExperiment/SpanExperimentPage.tsx`
>   - `frontend/src/pages/MarketAdmin/MarketAdminPage.tsx`

## E3
> - **Modelo:** 3.8 Flash

> - **Plataforma:** Gemini
> - **Cómo se usó:** Se uso en la logica de FeedEvents y StructuredLogger para tener una estable conexion con new relic.

> - **Archivos/partes afectadas:** 
>   - `frontend/src/hooks/useEventFeed.ts`
>   - `frontend/src/components/LiveActivityPanel.tsx`
>   - `frontend/src/components/LiveActivityPanel.css`
>   - `app/controllers/new_relic_webhooks_controller.rb`
>   - `app/controllers/events_controller.rb`
>   - `app/controllers/event_feed_controller.rb`