-- Aplicado en inti-treasury: conciliar_giros_rechazados_misma_cuenta
-- SECURITY INVOKER y permisos existentes de conciliación conservados.
-- Emparejamiento exacto, fechas efectivas originales, sin movimientos de tesorería.
alter table public.transferencias_bancarias_internas drop constraint transferencias_bancarias_internas_tipo_transferencia_check;
alter table public.transferencias_bancarias_internas add constraint transferencias_bancarias_internas_tipo_transferencia_check check (tipo_transferencia in ('MISMA_EMPRESA_MISMA_MONEDA','CAMBIO_MONEDA','INTERCOMPANIA','MONETIZACION_INTERCOMPANIA','GIRO_RECHAZADO'));
CREATE OR REPLACE FUNCTION public.resolver_transferencia_interna_ampliada(p_movimiento_bancario_id uuid, p_cuenta_contraparte_id uuid, p_tipo_transferencia text, p_movimiento_contraparte_id uuid DEFAULT NULL::uuid, p_intermediario_beneficiario_id uuid DEFAULT NULL::uuid, p_tasa_cambio numeric DEFAULT NULL::numeric, p_comentario text DEFAULT NULL::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare
  v_mb public.movimientos_bancarios%rowtype;
  v_cb public.cuentas_bancarias%rowtype;
  v_cb_contra public.cuentas_bancarias%rowtype;
  v_mb_contra public.movimientos_bancarios%rowtype;
  v_tipo text;
  v_salida_id uuid;
  v_entrada_id uuid;
  v_cuenta_origen uuid;
  v_cuenta_destino uuid;
  v_empresa_origen uuid;
  v_empresa_destino uuid;
  v_moneda_origen char(3);
  v_moneda_destino char(3);
  v_valor_origen numeric;
  v_valor_destino numeric;
  v_tasa numeric;
  v_transfer_id uuid;
  v_estado text;
  v_texto text;
  v_old_transfer_id uuid;
begin
  if not app_private.usuario_puede_conciliar() then raise exception 'Usuario no autorizado'; end if;

  v_tipo:=upper(trim(coalesce(p_tipo_transferencia,'')));
  if v_tipo not in ('MISMA_EMPRESA_MISMA_MONEDA','CAMBIO_MONEDA','INTERCOMPANIA','MONETIZACION_INTERCOMPANIA','GIRO_RECHAZADO') then
    raise exception 'Tipo de transferencia no valido';
  end if;

  if v_tipo='GIRO_RECHAZADO' then
    if p_movimiento_contraparte_id is null or p_movimiento_contraparte_id=p_movimiento_bancario_id then
      raise exception 'Debes seleccionar el movimiento de devolución';
    end if;
    perform id from public.movimientos_bancarios
    where id in (p_movimiento_bancario_id,p_movimiento_contraparte_id)
    order by id for update;
    if exists(select 1 from public.conciliaciones where movimiento_bancario_id in (p_movimiento_bancario_id,p_movimiento_contraparte_id) and estado='CONFIRMADA')
       or exists(select 1 from public.transferencias_bancarias_internas where movimiento_salida_id in (p_movimiento_bancario_id,p_movimiento_contraparte_id) or movimiento_entrada_id in (p_movimiento_bancario_id,p_movimiento_contraparte_id)) then
      raise exception 'Uno de los movimientos ya tiene una relación contable';
    end if;
  end if;

  select * into v_mb
  from public.movimientos_bancarios
  where id=p_movimiento_bancario_id
  for update;

  if not found then raise exception 'Movimiento bancario no encontrado'; end if;
  if v_mb.estado_conciliacion='CONCILIADO' then raise exception 'El movimiento bancario principal ya esta conciliado'; end if;

  select * into v_cb from public.cuentas_bancarias where id=v_mb.cuenta_bancaria_id;
  select * into v_cb_contra from public.cuentas_bancarias where id=p_cuenta_contraparte_id;
  if not found then raise exception 'Cuenta contraparte no encontrada'; end if;
  if v_tipo='GIRO_RECHAZADO' then
    if v_cb_contra.id<>v_cb.id then raise exception 'La devolución debe pertenecer a la misma cuenta'; end if;
  elsif v_cb_contra.id=v_cb.id then raise exception 'La cuenta contraparte debe ser distinta'; end if;
  if not coalesce(v_cb_contra.conciliacion_habilitada,false) then raise exception 'La cuenta contraparte no esta habilitada para conciliacion'; end if;

  if v_tipo='MISMA_EMPRESA_MISMA_MONEDA' and (v_cb_contra.empresa_id<>v_cb.empresa_id or v_cb_contra.moneda<>v_mb.moneda) then
    raise exception 'Este tipo exige misma empresa y misma moneda';
  end if;
  if v_tipo='CAMBIO_MONEDA' and (v_cb_contra.empresa_id<>v_cb.empresa_id or v_cb_contra.moneda=v_mb.moneda) then
    raise exception 'Cambio de moneda exige misma empresa y monedas diferentes';
  end if;
  if v_tipo='INTERCOMPANIA' and v_cb_contra.empresa_id=v_cb.empresa_id then
    raise exception 'Intercompania exige empresas diferentes';
  end if;
  if v_tipo='MONETIZACION_INTERCOMPANIA' and (v_cb_contra.empresa_id=v_cb.empresa_id or v_cb_contra.moneda=v_mb.moneda) then
    raise exception 'Monetizacion intercompania exige empresas y monedas diferentes';
  end if;

  if p_movimiento_contraparte_id is not null then
    select * into v_mb_contra
    from public.movimientos_bancarios
    where id=p_movimiento_contraparte_id
    for update;

    if not found then raise exception 'Movimiento contraparte no encontrado'; end if;

    if v_tipo='GIRO_RECHAZADO' then
      if v_mb.estado_conciliacion<>'PENDIENTE' or v_mb_contra.estado_conciliacion<>'PENDIENTE' then
        raise exception 'Ambos movimientos deben estar pendientes';
      end if;
      if v_mb_contra.valor<>v_mb.valor or v_mb_contra.moneda<>v_mb.moneda then
        raise exception 'La devolución debe tener igual valor y moneda';
      end if;
      if not ((v_mb.naturaleza='DEBITO' and v_mb_contra.naturaleza='CREDITO' and v_mb_contra.fecha_movimiento>=v_mb.fecha_movimiento)
           or (v_mb.naturaleza='CREDITO' and v_mb_contra.naturaleza='DEBITO' and v_mb.fecha_movimiento>=v_mb_contra.fecha_movimiento)) then
        raise exception 'El ingreso de devolución debe ser del mismo día o posterior al débito';
      end if;
    end if;

    if v_mb_contra.estado_conciliacion='CONCILIADO' then
      select (c.criterio->>'transferencia_id')::uuid
      into v_old_transfer_id
      from public.conciliaciones c
      where c.movimiento_bancario_id=v_mb_contra.id
        and c.estado='CONFIRMADA'
        and c.criterio->>'tipo_resolucion'='TRANSFERENCIA_INTERNA'
        and c.criterio->>'estado_transferencia'='PENDIENTE_CONTRAPARTE'
      order by c.confirmada_at desc nulls last, c.id
      limit 1;

      if v_old_transfer_id is null then
        raise exception 'El movimiento contraparte ya esta conciliado y no corresponde a una transferencia parcial reutilizable';
      end if;

      update public.conciliaciones
      set estado='RECHAZADA', updated_at=now()
      where movimiento_bancario_id=v_mb_contra.id
        and estado='CONFIRMADA'
        and criterio->>'tipo_resolucion'='TRANSFERENCIA_INTERNA'
        and criterio->>'estado_transferencia'='PENDIENTE_CONTRAPARTE';

      delete from public.transferencias_bancarias_internas
      where id=v_old_transfer_id
        and estado='PENDIENTE_CONTRAPARTE';

      update public.movimientos_bancarios
      set estado_conciliacion='PENDIENTE',updated_at=now()
      where id=v_mb_contra.id;
    end if;

    if v_mb_contra.cuenta_bancaria_id<>p_cuenta_contraparte_id then
      raise exception 'El movimiento contraparte no pertenece a la cuenta seleccionada';
    end if;
    if v_mb_contra.naturaleza=v_mb.naturaleza then
      raise exception 'La contraparte debe tener naturaleza opuesta';
    end if;
    if v_tipo='MISMA_EMPRESA_MISMA_MONEDA' and (v_mb_contra.valor<>v_mb.valor or v_mb_contra.moneda<>v_mb.moneda) then
      raise exception 'La contraparte debe tener igual valor y moneda';
    end if;

    if v_mb.naturaleza='DEBITO' then
      v_salida_id:=v_mb.id;
      v_entrada_id:=v_mb_contra.id;
      v_cuenta_origen:=v_mb.cuenta_bancaria_id;
      v_cuenta_destino:=v_mb_contra.cuenta_bancaria_id;
      v_empresa_origen:=v_cb.empresa_id;
      v_empresa_destino:=v_cb_contra.empresa_id;
      v_moneda_origen:=v_mb.moneda;
      v_moneda_destino:=v_mb_contra.moneda;
      v_valor_origen:=v_mb.valor;
      v_valor_destino:=v_mb_contra.valor;
    else
      v_salida_id:=v_mb_contra.id;
      v_entrada_id:=v_mb.id;
      v_cuenta_origen:=v_mb_contra.cuenta_bancaria_id;
      v_cuenta_destino:=v_mb.cuenta_bancaria_id;
      v_empresa_origen:=v_cb_contra.empresa_id;
      v_empresa_destino:=v_cb.empresa_id;
      v_moneda_origen:=v_mb_contra.moneda;
      v_moneda_destino:=v_mb.moneda;
      v_valor_origen:=v_mb_contra.valor;
      v_valor_destino:=v_mb.valor;
    end if;

    v_estado:='EMPAREJADA';

  else

    if v_mb.naturaleza='DEBITO' then
      v_salida_id:=v_mb.id;
      v_entrada_id:=null;
      v_cuenta_origen:=v_mb.cuenta_bancaria_id;
      v_cuenta_destino:=p_cuenta_contraparte_id;
      v_empresa_origen:=v_cb.empresa_id;
      v_empresa_destino:=v_cb_contra.empresa_id;
      v_moneda_origen:=v_mb.moneda;
      v_moneda_destino:=v_cb_contra.moneda;
      v_valor_origen:=v_mb.valor;
      v_valor_destino:=null;
    else
      v_salida_id:=v_mb.id;
      v_entrada_id:=null;
      v_cuenta_origen:=p_cuenta_contraparte_id;
      v_cuenta_destino:=v_mb.cuenta_bancaria_id;
      v_empresa_origen:=v_cb_contra.empresa_id;
      v_empresa_destino:=v_cb.empresa_id;
      v_moneda_origen:=v_cb_contra.moneda;
      v_moneda_destino:=v_mb.moneda;
      v_valor_origen:=null;
      v_valor_destino:=v_mb.valor;
    end if;

    v_estado:='PENDIENTE_CONTRAPARTE';
  end if;

  v_tasa:=p_tasa_cambio;
  if v_tasa is null and v_valor_origen is not null and v_valor_destino is not null and v_moneda_origen<>v_moneda_destino then
    v_tasa:=v_valor_destino/v_valor_origen;
  end if;

  if v_tipo in ('CAMBIO_MONEDA','MONETIZACION_INTERCOMPANIA') and v_estado='EMPAREJADA' and v_tasa is null then
    raise exception 'No fue posible determinar la tasa de cambio';
  end if;

  v_texto:=case v_tipo
    when 'GIRO_RECHAZADO' then 'Giro rechazado: salida y devolución en la misma cuenta, sin gasto operativo.'
    when 'MISMA_EMPRESA_MISMA_MONEDA' then 'Transferencia entre cuentas propias.'
    when 'CAMBIO_MONEDA' then 'Cambio de moneda entre cuentas propias.'
    when 'INTERCOMPANIA' then 'Transferencia interna entre empresas del grupo.'
    when 'MONETIZACION_INTERCOMPANIA' then 'Transferencia interna entre empresas del grupo con monetizacion.'
  end;

  if nullif(trim(coalesce(p_comentario,'')),'') is not null then
    v_texto:=v_texto||' '||trim(p_comentario);
  end if;

  insert into public.transferencias_bancarias_internas(
    empresa_id,movimiento_salida_id,movimiento_entrada_id,cuenta_origen_id,cuenta_destino_id,
    fecha_transferencia,valor,moneda,estado,comentario,created_by,
    tipo_transferencia,empresa_origen_id,empresa_destino_id,moneda_origen,valor_origen,
    moneda_destino,valor_destino,tasa_cambio,intermediario_beneficiario_id
  ) values (
    v_empresa_origen,v_salida_id,v_entrada_id,v_cuenta_origen,v_cuenta_destino,
    v_mb.fecha_movimiento,coalesce(v_valor_origen,v_valor_destino),coalesce(v_moneda_origen,v_moneda_destino),
    v_estado,v_texto,auth.uid(),v_tipo,v_empresa_origen,v_empresa_destino,v_moneda_origen,v_valor_origen,
    v_moneda_destino,v_valor_destino,v_tasa,p_intermediario_beneficiario_id
  ) returning id into v_transfer_id;

  update public.conciliaciones
  set estado='RECHAZADA',updated_at=now()
  where movimiento_bancario_id in (v_mb.id,p_movimiento_contraparte_id)
    and estado='PROPUESTA';

  insert into public.conciliaciones(
    movimiento_bancario_id,movimiento_tesoreria_id,estado,metodo,confianza,
    criterio,comentario,created_by,confirmada_by,confirmada_at
  ) values (
    v_mb.id,null,'CONFIRMADA','MANUAL',1.00,
    jsonb_build_object('tipo_resolucion','TRANSFERENCIA_INTERNA','subtipo',v_tipo,'transferencia_id',v_transfer_id,'estado_transferencia',v_estado,'impacto_operativo',false),
    v_texto,auth.uid(),auth.uid(),now()
  );

  update public.movimientos_bancarios
  set estado_conciliacion='CONCILIADO',naturaleza_patrimonial=case when v_tipo='GIRO_RECHAZADO' then 'TRANSFERENCIA_INTERNA' else naturaleza_patrimonial end,updated_at=now()
  where id=v_mb.id;

  if p_movimiento_contraparte_id is not null then
    insert into public.conciliaciones(
      movimiento_bancario_id,movimiento_tesoreria_id,estado,metodo,confianza,
      criterio,comentario,created_by,confirmada_by,confirmada_at
    ) values (
      p_movimiento_contraparte_id,null,'CONFIRMADA','MANUAL',1.00,
      jsonb_build_object('tipo_resolucion','TRANSFERENCIA_INTERNA','subtipo',v_tipo,'transferencia_id',v_transfer_id,'estado_transferencia',v_estado,'impacto_operativo',false),
      v_texto,auth.uid(),auth.uid(),now()
    );

    update public.movimientos_bancarios
    set estado_conciliacion='CONCILIADO',naturaleza_patrimonial=case when v_tipo='GIRO_RECHAZADO' then 'TRANSFERENCIA_INTERNA' else naturaleza_patrimonial end,updated_at=now()
    where id=p_movimiento_contraparte_id;
  end if;

  return jsonb_build_object(
    'transferencia_id',v_transfer_id,
    'tipo_transferencia',v_tipo,
    'estado',v_estado,
    'movimiento_principal',v_mb.id,
    'movimiento_contraparte',p_movimiento_contraparte_id,
    'tasa_cambio',v_tasa,
    'impacto_operativo',false
  );
end;
$function$;
CREATE OR REPLACE FUNCTION public.buscar_contrapartes_transferencia_ampliada(p_movimiento_bancario_id uuid)
 RETURNS TABLE(movimiento_bancario_id uuid, fecha_movimiento date, cuenta_bancaria_id uuid, empresa_id uuid, empresa_nombre text, banco text, numero_mask text, naturaleza text, valor numeric, moneda character, descripcion_original text, dias_diferencia integer, misma_empresa boolean, misma_moneda boolean, mismo_valor boolean)
 LANGUAGE sql
 SET search_path TO 'public', 'pg_temp'
AS $function$
  with origen as (
    select mb.*, cb.empresa_id
    from public.movimientos_bancarios mb
    join public.cuentas_bancarias cb on cb.id=mb.cuenta_bancaria_id
    where mb.id=p_movimiento_bancario_id
  ),
  candidatos as (
    select mb.*,
           exists (
             select 1
             from public.conciliaciones c
             where c.movimiento_bancario_id=mb.id
               and c.estado='CONFIRMADA'
               and c.criterio->>'tipo_resolucion'='TRANSFERENCIA_INTERNA'
               and c.criterio->>'estado_transferencia'='PENDIENTE_CONTRAPARTE'
           ) as es_transferencia_parcial
    from public.movimientos_bancarios mb
  )
  select
    mb.id,
    mb.fecha_movimiento,
    mb.cuenta_bancaria_id,
    cb.empresa_id,
    e.nombre_corto,
    cb.banco,
    cb.numero_mask,
    mb.naturaleza,
    mb.valor,
    mb.moneda,
    mb.descripcion_original,
    abs(mb.fecha_movimiento-o.fecha_movimiento)::integer,
    cb.empresa_id=o.empresa_id,
    mb.moneda=o.moneda,
    mb.valor=o.valor
  from origen o
  join candidatos mb
    on mb.id<>o.id
   and mb.naturaleza<>o.naturaleza
   and (
     (mb.cuenta_bancaria_id<>o.cuenta_bancaria_id and mb.fecha_movimiento between o.fecha_movimiento-7 and o.fecha_movimiento+7)
     or (mb.cuenta_bancaria_id=o.cuenta_bancaria_id and mb.moneda=o.moneda and mb.valor=o.valor
         and mb.estado_conciliacion='PENDIENTE'
         and ((o.naturaleza='DEBITO' and mb.fecha_movimiento>=o.fecha_movimiento)
           or (o.naturaleza='CREDITO' and mb.fecha_movimiento<=o.fecha_movimiento)))
   )
  join public.cuentas_bancarias cb on cb.id=mb.cuenta_bancaria_id
  join public.empresas e on e.id=cb.empresa_id
  where cb.conciliacion_habilitada=true
    and (
      mb.estado_conciliacion='PENDIENTE'
      or mb.es_transferencia_parcial
    )
  order by
    case when mb.moneda=o.moneda and mb.valor=o.valor then 0 else 1 end,
    abs(mb.fecha_movimiento-o.fecha_movimiento),
    mb.fecha_movimiento,
    e.nombre_corto,
    cb.banco;
$function$
;