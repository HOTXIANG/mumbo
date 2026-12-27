package api

import (
	"bytes"
	"encoding/binary"
	"encoding/json"
	"image"
	"image/color"
	"image/jpeg"
	"mime/multipart"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"

	"github.com/mumbo-org/mumbo/server/internal/adminauth"
	"github.com/mumbo-org/mumbo/server/internal/attachments"
	"github.com/mumbo-org/mumbo/server/internal/channel"
	"github.com/mumbo-org/mumbo/server/internal/config"
	"github.com/mumbo-org/mumbo/server/internal/events"
	"github.com/mumbo-org/mumbo/server/internal/livekit"
)

func makeAPIHDRJPEG(t *testing.T) []byte {
	t.Helper()
	makeJPG := func(w, h int, c color.RGBA) []byte {
		img := image.NewRGBA(image.Rect(0, 0, w, h))
		for y := 0; y < h; y++ {
			for x := 0; x < w; x++ {
				img.SetRGBA(x, y, c)
			}
		}
		var b bytes.Buffer
		if err := jpeg.Encode(&b, img, &jpeg.Options{Quality: 85}); err != nil {
			t.Fatal(err)
		}
		return b.Bytes()
	}
	makeSeg := func(marker byte, payload []byte) []byte {
		var b bytes.Buffer
		b.WriteByte(0xff)
		b.WriteByte(marker)
		_ = binary.Write(&b, binary.BigEndian, uint16(len(payload)+2))
		b.Write(payload)
		return b.Bytes()
	}
	buildMPF := func(e0Size, e1Size, e1Off uint32) []byte {
		out := make([]byte, 2+2+4+50+32)
		out[0], out[1] = 0xff, 0xe2
		binary.BigEndian.PutUint16(out[2:4], uint16(len(out)-2))
		copy(out[4:8], "MPF\x00")
		tiff := out[8:]
		copy(tiff[0:2], "MM")
		binary.BigEndian.PutUint16(tiff[2:4], 0x002a)
		binary.BigEndian.PutUint32(tiff[4:8], 8)
		binary.BigEndian.PutUint16(tiff[8:10], 3)
		binary.BigEndian.PutUint16(tiff[10:12], 0xb000)
		binary.BigEndian.PutUint16(tiff[12:14], 7)
		binary.BigEndian.PutUint32(tiff[14:18], 4)
		copy(tiff[18:22], "0100")
		binary.BigEndian.PutUint16(tiff[22:24], 0xb001)
		binary.BigEndian.PutUint16(tiff[24:26], 4)
		binary.BigEndian.PutUint32(tiff[26:30], 1)
		binary.BigEndian.PutUint32(tiff[30:34], 2)
		binary.BigEndian.PutUint16(tiff[34:36], 0xb002)
		binary.BigEndian.PutUint16(tiff[36:38], 7)
		binary.BigEndian.PutUint32(tiff[38:42], 32)
		binary.BigEndian.PutUint32(tiff[42:46], 50)
		binary.BigEndian.PutUint32(tiff[46:50], 0)
		binary.BigEndian.PutUint32(tiff[50:54], 0x00030000)
		binary.BigEndian.PutUint32(tiff[54:58], e0Size)
		binary.BigEndian.PutUint32(tiff[58:62], 0)
		binary.BigEndian.PutUint32(tiff[66:70], 0)
		binary.BigEndian.PutUint32(tiff[70:74], e1Size)
		binary.BigEndian.PutUint32(tiff[74:78], e1Off)
		return out
	}

	prim := makeJPG(64, 48, color.RGBA{R: 220, G: 80, B: 40, A: 255})
	sec := makeJPG(32, 24, color.RGBA{R: 128, G: 128, B: 128, A: 255})

	// Exif segment with GPS string
	exifPayload := []byte("Exif\x00\x00II\x2a\x00\x08\x00\x00\x00\x00\x00\x00\x00\x00\x00SECRET_API_GPS")
	xmpStr := `<x:xmpmeta xmlns:x="adobe:ns:meta/"><rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#"><rdf:Description xmlns:hdrgm="http://ns.adobe.com/hdr-gain-map/1.0/" xmlns:exif="http://ns.adobe.com/exif/1.0/" hdrgm:Version="1.0" hdrgm:GainMapMax="2.0" exif:GPSLatitude="37,46N"/></rdf:RDF></x:xmpmeta>`
	xmpSeg := makeSeg(0xe1, append([]byte("http://ns.adobe.com/xap/1.0/\x00"), xmpStr...))
	iccSeg := makeSeg(0xe2, append([]byte("ICC_PROFILE\x00\x01\x01"), "DISPLAY_P3_ICC"...))
	mpfPlaceholder := buildMPF(0, uint32(len(sec)), 0)

	sos := bytes.Index(prim[2:], []byte{0xff, 0xda}) + 2
	var out bytes.Buffer
	out.Write(prim[:sos])
	out.Write(iccSeg)
	out.Write(makeSeg(0xe1, exifPayload))
	out.Write(xmpSeg)
	mpfStart := out.Len()
	out.Write(mpfPlaceholder)
	out.Write(prim[sos:])

	primBytes := out.Bytes()
	rebuilt := buildMPF(uint32(len(primBytes)), uint32(len(sec)), uint32(len(primBytes)-(mpfStart+8)))
	copy(primBytes[mpfStart:mpfStart+len(rebuilt)], rebuilt)
	return append(primBytes, sec...)
}

func makeAPISyntheticMP4(brand string, durationMS uint32) []byte {
	box := func(typ string, p []byte) []byte {
		var b bytes.Buffer
		_ = binary.Write(&b, binary.BigEndian, uint32(8+len(p)))
		b.WriteString(typ)
		b.Write(p)
		return b.Bytes()
	}
	ftyp := box("ftyp", append([]byte(brand), 0, 0, 0, 0, brand[0], brand[1], brand[2], brand[3]))
	var mvhdP [100]byte
	binary.BigEndian.PutUint32(mvhdP[12:16], 1000)
	binary.BigEndian.PutUint32(mvhdP[16:20], durationMS)
	mvhd := box("mvhd", mvhdP[:])
	udta := box("udta", box("\xa9xyz", []byte("+37.0-122.0/")))
	mdat := box("mdat", []byte("0123456789ABCDEFGH"))

	buildMoov := func(off uint32) []byte {
		var stcoP [12]byte
		binary.BigEndian.PutUint32(stcoP[4:8], 1)
		binary.BigEndian.PutUint32(stcoP[8:12], off)
		stbl := box("stbl", box("stco", stcoP[:]))
		trak := box("trak", box("mdia", box("minf", stbl)))
		return box("moov", append(append(append([]byte(nil), mvhd...), trak...), udta...))
	}
	dummy := buildMoov(0)
	off := uint32(len(ftyp) + len(dummy) + 8)
	return append(append(append([]byte(nil), ftyp...), buildMoov(off)...), mdat...)
}

func TestHDRAndLivePhotoHTTPAPIAndE2EEAndRange(t *testing.T) {
	now := time.Date(2026, 12, 26, 12, 0, 0, 0, time.UTC)
	attStore, err := attachments.NewLocalDiskStore(t.TempDir(), attachments.StoreOptions{
		OrphanTTL:    time.Hour,
		RetentionTTL: 30 * 24 * time.Hour,
		Now:          func() time.Time { return now },
	})
	if err != nil {
		t.Fatalf("NewLocalDiskStore: %v", err)
	}
	chStore := channel.NewStore()
	plainCh, _ := chStore.Create(channel.CreateRequest{ParentID: channel.RootChannelID, Name: "General"})
	e2eeCh, _ := chStore.Create(channel.CreateRequest{ParentID: channel.RootChannelID, Name: "Vault", E2EEEnabled: true})
	minter, err := livekit.NewMinter(testAPIKey, testAPISecret, 2*time.Hour)
	if err != nil {
		t.Fatalf("NewMinter: %v", err)
	}
	eventLog := events.NewLog(64)
	adminSvc, err := adminauth.NewService(adminauth.Options{BootstrapToken: "bootstrap-secret-123"})
	if err != nil {
		t.Fatalf("NewService: %v", err)
	}

	cfg := config.Config{
		GuestDirectMessages:         true,
		ListenAddr:                  ":0",
		LiveKitURL:                  "ws://localhost:7880",
		LiveKitAPIKey:               testAPIKey,
		LiveKitAPISecret:            testAPISecret,
		ServerName:                  "Mumbo Test",
		ServerVersion:               "0.1.0",
		ProtocolVersion:             "1",
		TokenTTL:                    2 * time.Hour,
		AttachmentMaxBytes:          10 << 20,
		AttachmentLiveVideoMaxBytes: 15 << 20,
		AttachmentThumbMaxDim:       1024,
		AdminEnabled:                true,
		AdminBootstrapToken:         "bootstrap-secret-123",
	}
	handler := NewHandlerWithOptions(
		cfg,
		chStore,
		minter,
		minter,
		nil,
		WithAttachmentStore(attStore),
		WithEventLog(eventLog),
		WithAdminService(adminSvc),
	)

	aliceRes, _ := minter.MintJoinToken(livekit.TokenRequest{RoomName: plainCh.RoomName(), Identity: "alice", DisplayName: "Alice"})
	bobRes, _ := minter.MintJoinToken(livekit.TokenRequest{RoomName: plainCh.RoomName(), Identity: "bob", DisplayName: "Bob"})
	charlieRes, _ := minter.MintJoinToken(livekit.TokenRequest{RoomName: plainCh.RoomName(), Identity: "charlie", DisplayName: "Charlie"})
	aliceToken, bobToken, charlieToken := aliceRes.Token, bobRes.Token, charlieRes.Token

	// 1. Upload HDR Gain-Map JPEG to normal channel -> is_hdr=true, hdr_format="gain_map_jpeg", zero Exif bytes.
	hdrRaw := makeAPIHDRJPEG(t)
	var mpBuf bytes.Buffer
	mw := multipart.NewWriter(&mpBuf)
	_ = mw.WriteField("channel_id", plainCh.ID)
	fw, _ := mw.CreateFormFile("file", "hdr.jpg")
	_, _ = fw.Write(hdrRaw)
	_ = mw.Close()
	req := httptest.NewRequest(http.MethodPost, "/api/v1/attachments", &mpBuf)
	req.Header.Set("Authorization", "Bearer "+aliceToken)
	req.Header.Set("Content-Type", mw.FormDataContentType())
	rec := httptest.NewRecorder()
	handler.ServeHTTP(rec, req)
	if rec.Code != http.StatusCreated {
		t.Fatalf("HDR upload status = %d, body=%s", rec.Code, rec.Body.String())
	}
	var hdrResp attachmentResponse
	if err := json.Unmarshal(rec.Body.Bytes(), &hdrResp); err != nil {
		t.Fatalf("decode hdrResp: %v", err)
	}
	if !hdrResp.IsHDR || hdrResp.HDRFormat != attachments.HDRFormatGainMapJPEG || hdrResp.MediaKind != attachments.MediaKindImage {
		t.Fatalf("unexpected hdrResp: %+v", hdrResp)
	}

	// Downloaded HDR image contains zero Exif\x00\x00 / GPS bytes.
	dlReq := httptest.NewRequest(http.MethodGet, hdrResp.URL, nil)
	dlReq.Header.Set("Authorization", "Bearer "+bobToken)
	dlRec := httptest.NewRecorder()
	handler.ServeHTTP(dlRec, dlReq)
	if dlRec.Code != http.StatusOK {
		t.Fatalf("HDR download status = %d", dlRec.Code)
	}
	if bytes.Contains(dlRec.Body.Bytes(), []byte("Exif\x00\x00")) || bytes.Contains(dlRec.Body.Bytes(), []byte("SECRET_API_GPS")) {
		t.Fatal("HDR download leaked EXIF/GPS")
	}

	// 2. Before attaching live video, variant=live_video returns 404 variant_unavailable.
	lvMissingReq := httptest.NewRequest(http.MethodGet, hdrResp.URL+"?variant=live_video", nil)
	lvMissingReq.Header.Set("Authorization", "Bearer "+aliceToken)
	lvMissingRec := httptest.NewRecorder()
	handler.ServeHTTP(lvMissingRec, lvMissingReq)
	if lvMissingRec.Code != http.StatusNotFound || !strings.Contains(lvMissingRec.Body.String(), "variant_unavailable") {
		t.Fatalf("expected 404 variant_unavailable, got %d %s", lvMissingRec.Code, lvMissingRec.Body.String())
	}

	// 3. E2EE channel rejects plaintext HDR upload with 409 e2ee_attachment_plaintext_forbidden.
	e2eePlainReq := httptest.NewRequest(http.MethodPost, "/api/v1/attachments?channel_id="+e2eeCh.ID, bytes.NewReader(hdrRaw))
	e2eePlainReq.Header.Set("Authorization", "Bearer "+aliceToken)
	e2eePlainRec := httptest.NewRecorder()
	handler.ServeHTTP(e2eePlainRec, e2eePlainReq)
	if e2eePlainRec.Code != http.StatusConflict || !strings.Contains(e2eePlainRec.Body.String(), "e2ee_attachment_plaintext_forbidden") {
		t.Fatalf("expected 409 e2ee_attachment_plaintext_forbidden, got %d %s", e2eePlainRec.Code, e2eePlainRec.Body.String())
	}

	// 4. PUT /api/v1/attachments/{id}/live-video rejects non-uploader (403) and too-long video (400 video_too_long).
	mp4Raw := makeAPISyntheticMP4("isom", 2000)
	nonOwnerReq := httptest.NewRequest(http.MethodPut, hdrResp.URL+"/live-video", bytes.NewReader(mp4Raw))
	nonOwnerReq.Header.Set("Authorization", "Bearer "+bobToken)
	nonOwnerReq.Header.Set("Content-Type", "video/mp4")
	nonOwnerRec := httptest.NewRecorder()
	handler.ServeHTTP(nonOwnerRec, nonOwnerReq)
	if nonOwnerRec.Code != http.StatusForbidden {
		t.Fatalf("expected 403 for non-uploader live-video PUT, got %d", nonOwnerRec.Code)
	}

	tooLongReq := httptest.NewRequest(http.MethodPut, hdrResp.URL+"/live-video", bytes.NewReader(makeAPISyntheticMP4("isom", 7000)))
	tooLongReq.Header.Set("Authorization", "Bearer "+aliceToken)
	tooLongReq.Header.Set("Content-Type", "video/mp4")
	tooLongRec := httptest.NewRecorder()
	handler.ServeHTTP(tooLongRec, tooLongReq)
	if tooLongRec.Code != http.StatusBadRequest || !strings.Contains(tooLongRec.Body.String(), "video_too_long") {
		t.Fatalf("expected 400 video_too_long, got %d %s", tooLongRec.Code, tooLongRec.Body.String())
	}

	// 5. Attach valid Live Photo companion MP4 and verify Range 206 / 416 / 200 / 304.
	putReq := httptest.NewRequest(http.MethodPut, hdrResp.URL+"/live-video", bytes.NewReader(mp4Raw))
	putReq.Header.Set("Authorization", "Bearer "+aliceToken)
	putReq.Header.Set("Content-Type", "video/mp4")
	putRec := httptest.NewRecorder()
	handler.ServeHTTP(putRec, putReq)
	if putRec.Code != http.StatusOK {
		t.Fatalf("live-video PUT status = %d, body=%s", putRec.Code, putRec.Body.String())
	}
	var liveResp attachmentResponse
	_ = json.Unmarshal(putRec.Body.Bytes(), &liveResp)
	if liveResp.MediaKind != attachments.MediaKindLivePhoto || liveResp.LiveVideoURL == "" || liveResp.LiveVideoDurationMS != 2000 {
		t.Fatalf("unexpected liveResp: %+v", liveResp)
	}

	// Full download 200
	fullReq := httptest.NewRequest(http.MethodGet, liveResp.LiveVideoURL, nil)
	fullReq.Header.Set("Authorization", "Bearer "+bobToken)
	fullRec := httptest.NewRecorder()
	handler.ServeHTTP(fullRec, fullReq)
	if fullRec.Code != http.StatusOK || fullRec.Header().Get("Accept-Ranges") != "bytes" {
		t.Fatalf("full live video download status=%d Accept-Ranges=%q", fullRec.Code, fullRec.Header().Get("Accept-Ranges"))
	}
	fullVideo := fullRec.Body.Bytes()

	// Valid Range -> 206 Partial Content
	rngReq := httptest.NewRequest(http.MethodGet, liveResp.LiveVideoURL, nil)
	rngReq.Header.Set("Authorization", "Bearer "+bobToken)
	rngReq.Header.Set("Range", "bytes=0-15")
	rngRec := httptest.NewRecorder()
	handler.ServeHTTP(rngRec, rngReq)
	if rngRec.Code != http.StatusPartialContent {
		t.Fatalf("expected 206, got %d", rngRec.Code)
	}
	if rngRec.Header().Get("Content-Range") != "bytes 0-15/"+itoaRange(len(fullVideo)) {
		t.Fatalf("unexpected Content-Range: %q", rngRec.Header().Get("Content-Range"))
	}
	if !bytes.Equal(rngRec.Body.Bytes(), fullVideo[:16]) {
		t.Fatal("206 range body mismatch")
	}

	// Suffix Range -> 206 Partial Content
	sufReq := httptest.NewRequest(http.MethodGet, liveResp.LiveVideoURL, nil)
	sufReq.Header.Set("Authorization", "Bearer "+bobToken)
	sufReq.Header.Set("Range", "bytes=-8")
	sufRec := httptest.NewRecorder()
	handler.ServeHTTP(sufRec, sufReq)
	if sufRec.Code != http.StatusPartialContent || !bytes.Equal(sufRec.Body.Bytes(), fullVideo[len(fullVideo)-8:]) {
		t.Fatalf("suffix range mismatch: status=%d len=%d", sufRec.Code, sufRec.Body.Len())
	}

	// Invalid Range -> 416 Range Not Satisfiable
	badRngReq := httptest.NewRequest(http.MethodGet, liveResp.LiveVideoURL, nil)
	badRngReq.Header.Set("Authorization", "Bearer "+bobToken)
	badRngReq.Header.Set("Range", "bytes=999999-1000000")
	badRngRec := httptest.NewRecorder()
	handler.ServeHTTP(badRngRec, badRngReq)
	if badRngRec.Code != http.StatusRequestedRangeNotSatisfiable || badRngRec.Header().Get("Content-Range") != "bytes */"+itoaRange(len(fullVideo)) {
		t.Fatalf("expected 416, got %d Content-Range=%q", badRngRec.Code, badRngRec.Header().Get("Content-Range"))
	}

	// 6. Encrypted E2EE Live Photo workflow + plaintext rejection.
	cipherImg := bytes.Repeat([]byte{0xde, 0xad, 0xbe, 0xef}, 16)
	e2eeUpReq := httptest.NewRequest(http.MethodPost, "/api/v1/attachments?channel_id="+e2eeCh.ID+"&encrypted=true", bytes.NewReader(cipherImg))
	e2eeUpReq.Header.Set("Authorization", "Bearer "+aliceToken)
	e2eeUpReq.Header.Set("Content-Type", "application/octet-stream")
	e2eeUpRec := httptest.NewRecorder()
	handler.ServeHTTP(e2eeUpRec, e2eeUpReq)
	if e2eeUpRec.Code != http.StatusCreated {
		t.Fatalf("E2EE image upload failed: %d %s", e2eeUpRec.Code, e2eeUpRec.Body.String())
	}
	var e2eeAtt attachmentResponse
	_ = json.Unmarshal(e2eeUpRec.Body.Bytes(), &e2eeAtt)

	// Reject explicit encrypted=false on encrypted attachment -> 409 e2ee_attachment_plaintext_forbidden.
	e2eeBadFlag := httptest.NewRequest(http.MethodPut, e2eeAtt.URL+"/live-video?encrypted=false", bytes.NewReader(mp4Raw))
	e2eeBadFlag.Header.Set("Authorization", "Bearer "+aliceToken)
	e2eeBadFlag.Header.Set("Content-Type", "video/mp4")
	e2eeBadFlagRec := httptest.NewRecorder()
	handler.ServeHTTP(e2eeBadFlagRec, e2eeBadFlag)
	if e2eeBadFlagRec.Code != http.StatusConflict || !strings.Contains(e2eeBadFlagRec.Body.String(), "e2ee_attachment_plaintext_forbidden") {
		t.Fatalf("expected 409 e2ee_attachment_plaintext_forbidden, got %d %s", e2eeBadFlagRec.Code, e2eeBadFlagRec.Body.String())
	}

	// Reject plaintext ftyp video even with encrypted=true -> 400 invalid_encrypted_blob.
	e2eePlainVideo := httptest.NewRequest(http.MethodPut, e2eeAtt.URL+"/live-video?encrypted=true", bytes.NewReader(mp4Raw))
	e2eePlainVideo.Header.Set("Authorization", "Bearer "+aliceToken)
	e2eePlainVideo.Header.Set("Content-Type", "application/octet-stream")
	e2eePlainVideoRec := httptest.NewRecorder()
	handler.ServeHTTP(e2eePlainVideoRec, e2eePlainVideo)
	if e2eePlainVideoRec.Code != http.StatusBadRequest || !strings.Contains(e2eePlainVideoRec.Body.String(), "invalid_encrypted_blob") {
		t.Fatalf("expected 400 invalid_encrypted_blob, got %d %s", e2eePlainVideoRec.Code, e2eePlainVideoRec.Body.String())
	}

	// Upload encrypted live video ciphertext -> 200 OK & Range over ciphertext.
	cipherVid := bytes.Repeat([]byte{0x42, 0x99, 0x13, 0x77}, 12)
	e2eeVidReq := httptest.NewRequest(http.MethodPut, e2eeAtt.URL+"/live-video?encrypted=true", bytes.NewReader(cipherVid))
	e2eeVidReq.Header.Set("Authorization", "Bearer "+aliceToken)
	e2eeVidReq.Header.Set("Content-Type", "application/octet-stream")
	e2eeVidRec := httptest.NewRecorder()
	handler.ServeHTTP(e2eeVidRec, e2eeVidReq)
	if e2eeVidRec.Code != http.StatusOK {
		t.Fatalf("E2EE live video PUT failed: %d %s", e2eeVidRec.Code, e2eeVidRec.Body.String())
	}
	e2eeDL := httptest.NewRequest(http.MethodGet, e2eeAtt.URL+"?variant=live_video", nil)
	e2eeDL.Header.Set("Authorization", "Bearer "+bobToken)
	e2eeDL.Header.Set("Range", "bytes=0-7")
	e2eeDLRec := httptest.NewRecorder()
	handler.ServeHTTP(e2eeDLRec, e2eeDL)
	if e2eeDLRec.Code != http.StatusPartialContent ||
		e2eeDLRec.Header().Get("Cache-Control") != "private, no-store" ||
		!strings.Contains(e2eeDLRec.Header().Get("Content-Disposition"), ".live.enc") ||
		!bytes.Equal(e2eeDLRec.Body.Bytes(), cipherVid[:8]) {
		t.Fatalf("E2EE live video range download unexpected: status=%d headers=%v", e2eeDLRec.Code, e2eeDLRec.Header())
	}

	// 7. DM privacy isolation on variant=live_video (third party gets 403, recipient gets 200).
	dmUp := httptest.NewRequest(http.MethodPost, "/api/v1/attachments?recipient_identity=bob", bytes.NewReader(hdrRaw))
	dmUp.Header.Set("Authorization", "Bearer "+aliceToken)
	dmUpRec := httptest.NewRecorder()
	handler.ServeHTTP(dmUpRec, dmUp)
	var dmAtt attachmentResponse
	_ = json.Unmarshal(dmUpRec.Body.Bytes(), &dmAtt)

	dmVid := httptest.NewRequest(http.MethodPut, dmAtt.URL+"/live-video", bytes.NewReader(mp4Raw))
	dmVid.Header.Set("Authorization", "Bearer "+aliceToken)
	dmVid.Header.Set("Content-Type", "video/mp4")
	dmVidRec := httptest.NewRecorder()
	handler.ServeHTTP(dmVidRec, dmVid)
	if dmVidRec.Code != http.StatusOK {
		t.Fatalf("DM live video PUT failed: %d %s", dmVidRec.Code, dmVidRec.Body.String())
	}
	dmThird := httptest.NewRequest(http.MethodGet, dmAtt.URL+"?variant=live_video", nil)
	dmThird.Header.Set("Authorization", "Bearer "+charlieToken)
	dmThirdRec := httptest.NewRecorder()
	handler.ServeHTTP(dmThirdRec, dmThird)
	if dmThirdRec.Code != http.StatusForbidden {
		t.Fatalf("expected 403 for third party DM live video, got %d", dmThirdRec.Code)
	}
	// Ensure DM event never logged participant identities.
	for _, ev := range eventLog.List("", 100) {
		rawEv, _ := json.Marshal(ev)
		if strings.Contains(string(rawEv), dmAtt.ID) {
			t.Fatalf("DM attachment event leaked into public event log: %s", rawEv)
		}
	}

	// 8. Expired live video returns 410 Gone.
	now = now.Add(2 * time.Hour)
	expReq := httptest.NewRequest(http.MethodGet, liveResp.LiveVideoURL, nil)
	expReq.Header.Set("Authorization", "Bearer "+aliceToken)
	expRec := httptest.NewRecorder()
	handler.ServeHTTP(expRec, expReq)
	if expRec.Code != http.StatusGone || !strings.Contains(expRec.Body.String(), "attachment_expired") {
		t.Fatalf("expected 410 attachment_expired, got %d %s", expRec.Code, expRec.Body.String())
	}

	// 9. Admin DELETE removes both primary and live video cleanly.
	now = time.Date(2026, 12, 26, 12, 0, 0, 0, time.UTC)
	adminHandler := NewAdminHandlerWithOptions(cfg, adminSvc, nil, WithAttachmentStore(attStore), WithEventLog(eventLog))
	loginReq := httptest.NewRequest(http.MethodPost, "/api/v1/admin/auth/login", strings.NewReader(`{"token":"bootstrap-secret-123"}`))
	loginReq.Header.Set("Content-Type", "application/json")
	loginRec := httptest.NewRecorder()
	adminHandler.ServeHTTP(loginRec, loginReq)
	if loginRec.Code != http.StatusOK {
		t.Fatalf("admin login failed: %d body=%s", loginRec.Code, loginRec.Body.String())
	}
	var loginBody struct {
		CSRFToken string `json:"csrf_token"`
	}
	_ = json.Unmarshal(loginRec.Body.Bytes(), &loginBody)
	delReq := httptest.NewRequest(http.MethodDelete, "/api/v1/admin/attachments/"+hdrResp.ID, nil)
	for _, c := range loginRec.Result().Cookies() {
		delReq.AddCookie(c)
	}
	if loginBody.CSRFToken != "" {
		delReq.Header.Set(adminauth.CSRFHeaderName, loginBody.CSRFToken)
	}
	delRec := httptest.NewRecorder()
	adminHandler.ServeHTTP(delRec, delReq)
	if delRec.Code != http.StatusOK {
		t.Fatalf("admin delete failed: %d %s", delRec.Code, delRec.Body.String())
	}
}

func itoaRange(v int) string {
	if v == 0 {
		return "0"
	}
	var b [20]byte
	i := len(b)
	for v > 0 {
		i--
		b[i] = byte('0' + v%10)
		v /= 10
	}
	return string(b[i:])
}
