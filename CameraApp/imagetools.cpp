/*
 * Copyright (C) 2026 Herman van Hazendonk <github.com@herrie.org>
 *
 * This program is free software; you can redistribute it and/or modify
 * it under the terms of the GNU General Public License as published by
 * the Free Software Foundation; version 3.
 *
 * This program is distributed in the hope that it will be useful,
 * but WITHOUT ANY WARRANTY; without even the implied warranty of
 * MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
 * GNU General Public License for more details.
 *
 * You should have received a copy of the GNU General Public License
 * along with this program.  If not, see <http://www.gnu.org/licenses/>.
 */

#include "imagetools.h"
#include "jpegexif.h"

#include <QBuffer>
#include <QCoreApplication>
#include <QFile>
#include <QImage>
#include <QImageReader>
#include <QImageWriter>
#include <QPointer>
#include <QSaveFile>
#include <QThreadPool>

#include <cmath>

ImageTools::ImageTools(QObject *parent)
    : QObject(parent)
{
}

void ImageTools::process(const QString &path, const QVariantMap &options)
{
    QPointer<ImageTools> guard(this);
    QThreadPool::globalInstance()->start([guard, path, options] {
        QString error;
        const bool ok = processFile(path, options, &error);
        QMetaObject::invokeMethod(QCoreApplication::instance(), [guard, path, ok, error] {
            if (guard)
                Q_EMIT guard->finished(path, ok, error);
        }, Qt::QueuedConnection);
    });
}

/* The size kept of a picture of `size`: the centre 1/zoom of it, then of that
 * the middle part whose long side is `aspect` times its short one (0: as it
 * is). Only ever narrower, never wider: a 4:3 picture asked for 16:9 loses
 * height. The orientation does not come into it, as the ratio is long side to
 * short side. */
QSize ImageTools::keptSize(const QSize &size, double zoom, double aspect)
{
    int w = std::max(1, int(std::lround(size.width() / std::max(1.0, zoom))));
    int h = std::max(1, int(std::lround(size.height() / std::max(1.0, zoom))));
    if (aspect >= 1.0) {
        int &longSide = w >= h ? w : h;
        int &shortSide = w >= h ? h : w;
        if (longSide > shortSide * aspect + 0.5)
            longSide = std::max(1, int(std::lround(shortSide * aspect)));
        else if (longSide < shortSide * aspect - 0.5)
            shortSide = std::max(1, int(std::lround(longSide / aspect)));
    }
    return QSize(w, h);
}

/* The middle of the picture, as keptSize() gives it, encoded afresh, with
 * *kept set to its size; when nothing is cut off, the picture as it is and
 * *kept left invalid. */
static QByteArray cropped(const QByteArray &jpeg, double zoom, double aspect, QSize *kept,
                          QString *error)
{
    QBuffer in;
    in.setData(jpeg);
    in.open(QIODevice::ReadOnly);
    QImageReader reader(&in, "jpeg");
    // Applied to the picture as stored; the orientation is EXIF's business.
    reader.setAutoTransform(false);
    const QSize size = reader.size();
    if (!size.isValid()) {
        *error = QStringLiteral("cannot read the picture");
        return QByteArray();
    }
    const QSize keep = ImageTools::keptSize(size, zoom, aspect);
    if (keep == size)
        return jpeg;
    *kept = keep;
    const int w = keep.width();
    const int h = keep.height();
    reader.setClipRect(QRect((size.width() - w) / 2, (size.height() - h) / 2, w, h));
    const QImage image = reader.read();
    if (image.isNull()) {
        *error = reader.errorString();
        return QByteArray();
    }

    QBuffer out;
    out.open(QIODevice::WriteOnly);
    QImageWriter writer(&out, "jpeg");
    writer.setQuality(95);
    if (!writer.write(image)) {
        *error = writer.errorString();
        return QByteArray();
    }
    return out.data();
}

bool ImageTools::processFile(const QString &path, const QVariantMap &options, QString *error)
{
    QFile file(path);
    if (!file.open(QIODevice::ReadOnly)) {
        *error = file.errorString();
        return false;
    }
    QByteArray jpeg = file.readAll();
    file.close();

    QByteArray exif = JpegExif::exifSegment(jpeg);

    const double zoom = options.value(QStringLiteral("zoom"), 1.0).toDouble();
    const double aspect = options.value(QStringLiteral("aspect"), 0.0).toDouble();
    if (!std::isfinite(zoom) || !std::isfinite(aspect) || (aspect != 0.0 && aspect < 1.0)) {
        *error = QStringLiteral("not a crop");
        return false;
    }
    QSize kept;
    if (zoom > 1.001 || aspect >= 1.0) {
        jpeg = cropped(jpeg, zoom, aspect, &kept, error);
        if (jpeg.isEmpty())
            return false;
    }
    const bool isCropped = kept.isValid();

    const bool hasLocation = options.contains(QStringLiteral("latitude"))
        && options.contains(QStringLiteral("longitude"));
    JpegExif::Location location{};
    if (hasLocation) {
        location.latitude = options.value(QStringLiteral("latitude")).toDouble();
        location.longitude = options.value(QStringLiteral("longitude")).toDouble();
        location.hasAltitude = options.contains(QStringLiteral("altitude"))
            && std::isfinite(options.value(QStringLiteral("altitude")).toDouble());
        location.altitude = location.hasAltitude ? options.value(QStringLiteral("altitude")).toDouble() : 0.0;
        if (!std::isfinite(location.latitude) || !std::isfinite(location.longitude)
            || std::fabs(location.latitude) > 90.0 || std::fabs(location.longitude) > 180.0) {
            *error = QStringLiteral("not a position");
            return false;
        }
    }
    const int orientation = options.contains(QStringLiteral("rotation"))
        ? JpegExif::orientationForRotation(options.value(QStringLiteral("rotation")).toInt())
        : 0;

    /* The exposure compensation the camera applied, in EV. Some HALs (the
     * Q25's) write their internal step count there instead. */
    const bool hasExposureBias = options.contains(QStringLiteral("exposureBias"));
    const double exposureBias = options.value(QStringLiteral("exposureBias")).toDouble();

    if (hasLocation || orientation || isCropped || hasExposureBias) {
        const QByteArray newExif = JpegExif::edited(exif, hasLocation ? &location : nullptr, orientation,
                                                    hasExposureBias ? &exposureBias : nullptr,
                                                    isCropped ? &kept : nullptr);
        if (newExif.isEmpty()) {
            *error = QStringLiteral("cannot write the EXIF data");
            return false;
        }
        jpeg = JpegExif::withExifSegment(jpeg, newExif);
        if (jpeg.isEmpty()) {
            *error = QStringLiteral("not a JPEG");
            return false;
        }
    }

    // Written aside and renamed over, so a crash never leaves half a photo.
    QSaveFile out(path);
    if (!out.open(QIODevice::WriteOnly) || out.write(jpeg) != jpeg.size() || !out.commit()) {
        *error = out.errorString();
        return false;
    }
    return true;
}
